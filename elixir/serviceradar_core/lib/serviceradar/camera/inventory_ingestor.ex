defmodule ServiceRadar.Camera.InventoryIngestor do
  @moduledoc """
  Ingests camera discovery descriptors from plugin results into normalized inventory.

  Both check results and streamed batches must arrive already reduced by
  `ServiceRadar.Camera.StreamAddressReduction` so no stream address reaches
  inventory. Inventory keeps only non-secret stream facts
  (design D3 of `resolve-camera-stream-sources-at-edge`):

    * each profile's `source_origin`: the origin a plugin reports
      (`source_origin`), or else the origin of the stream URL an older plugin
      still reports, on the profile or else on the camera;
    * each source's `discovery_assignment_id`: the assignment in the result's
      host-stamped provenance (`PluginResultProvenance`), never an id the
      plugin's payload names. A result without provenance leaves the stored id
      as it is.

  Camera lifecycle (OpenSpec `add-camera-walls-and-dashboard-catalog`, D2):
  `ServiceRadar.Camera.RetiredSourceObservation` keeps a deleted or removed
  camera retired while its vendor still reports it, and reactivates one the
  vendor reports again; `ServiceRadar.Camera.InventoryReconciliation` marks
  missing, then retires, the cameras a complete snapshot omits. A descriptor that
  fails is reported by camera without stopping the rest of the payload
  (`ServiceRadar.Camera.InventoryIngestTally`).
  """

  @behaviour ServiceRadar.Observability.PluginResultHandler

  import Ash.Expr

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Ash.NotificationQueue
  alias ServiceRadar.Ash.Page
  alias ServiceRadar.Camera.DeletedDeviceReports
  alias ServiceRadar.Camera.InventoryIngestTally
  alias ServiceRadar.Camera.InventoryReconciliation
  alias ServiceRadar.Camera.PtzCapabilities
  alias ServiceRadar.Camera.RetiredSourceObservation
  alias ServiceRadar.Camera.Source
  alias ServiceRadar.Camera.StreamAddressReduction
  alias ServiceRadar.Camera.StreamProfile
  alias ServiceRadar.EventWriter.FieldParser
  alias ServiceRadar.Identity.AliasPolicy
  alias ServiceRadar.Identity.DeviceAliasState
  alias ServiceRadar.Inventory.Availability
  alias ServiceRadar.Inventory.Availability.LegacyWrites
  alias ServiceRadar.Inventory.Device
  alias ServiceRadar.Inventory.DeviceClaimPolicy
  alias ServiceRadar.Inventory.DeviceIdentifier
  alias ServiceRadar.Inventory.Identity.DecisionLog
  alias ServiceRadar.Inventory.IdentityReconciler
  alias ServiceRadar.Inventory.Sync.Aliases
  alias ServiceRadar.Inventory.Sync.AttributeStrength
  alias ServiceRadar.Inventory.Sync.DeviceWrites
  alias ServiceRadar.Inventory.Sync.Enrichment
  alias ServiceRadar.Inventory.Sync.RankedAttributeWrite
  alias ServiceRadar.Observability.PluginResultHandler
  alias ServiceRadar.Observability.PluginResultHandlerOutcome
  alias ServiceRadar.Observability.PluginResultProvenance
  alias ServiceRadar.Plugins.PluginAssignment

  require Ash.Query
  require Logger

  @status_availability_labels %{true => "available", false => "unavailable"}
  @local_relay_metadata_keys [{"insecure_skip_verify", :insecure_skip_verify}]
  @profile_metadata_keys ~w(
    source width height fps bitrate auth_mode credential_reference_id protocol insecure_skip_verify
  )
  @camera_ip_source "camera_plugin"
  @source_origin_keys ["source_origin", "sourceOrigin"]
  @source_url_keys ["source_url", "sourceUrl", "rtsp_url", "rtspUrl"]
  @stream_url_keys ["url", "source_url", "sourceUrl", "rtsp_url", "rtspUrl"]
  @profile_source_url_keys [
    "source_url_override",
    "sourceUrlOverride",
    "source_url",
    "sourceUrl",
    "rtsp_url",
    "rtspUrl"
  ]
  @profile_id_keys ["vendor_profile_id", "vendorProfileId", "profile_id", "profileId", "id"]
  @settled_reasons []
  @axis_identity_refused "axis_hostname_camera_id_refused"
  @camera_id_keys ["vendor_camera_id", "vendorCameraId", "camera_id", "cameraId", "id"]
  @device_uid_keys [
    "device_uid",
    "deviceUid",
    "device_id",
    "deviceId",
    "canonical_device_id",
    "canonicalDeviceId",
    "uid"
  ]
  @camera_discovery_source "camera_plugin"
  @refused_reasons [
    :invalid_camera_inventory_payload,
    :missing_camera_identity,
    :agent_managed_source_device,
    :invalid_camera_update_target
  ]

  @impl PluginResultHandler
  def settled_reasons, do: @settled_reasons

  @impl PluginResultHandler
  def refused_reasons, do: @refused_reasons

  @impl PluginResultHandler
  @spec supports?(map() | list(), map()) :: boolean()
  def supports?(payload, status \\ %{})

  def supports?(payload, status) when is_list(payload) do
    Enum.any?(payload, &supports?(&1, status))
  end

  def supports?(payload, _status) when is_map(payload) do
    malformed_camera_descriptors_envelope?(payload) or
      payload
      |> extract_camera_descriptors_with_refusals()
      |> Enum.any?()
  end

  def supports?(_payload, _status), do: false

  @impl PluginResultHandler
  @spec ingest(map() | list(), map(), keyword()) :: PluginResultHandlerOutcome.t()
  def ingest(payload, status, opts \\ [])

  def ingest(payload, status, opts) when is_list(payload) do
    payload
    |> Enum.find(&supports?(&1, status))
    |> case do
      nil -> :ok
      entry -> ingest(entry, status, opts)
    end
  end

  def ingest(payload, status, opts) when is_map(payload) do
    if malformed_camera_descriptors_envelope?(payload) do
      {:refused, :invalid_camera_inventory_payload, status_metadata(status)}
    else
      context = build_ingest_context(payload, status, opts)
      metadata = status_metadata(status)

      context.descriptors
      |> Enum.reduce(InventoryIngestTally.new(), fn descriptor, tally ->
        descriptor
        |> ingest_descriptor(context)
        |> then(&InventoryIngestTally.add(tally, &1, source_identity(descriptor)))
      end)
      |> InventoryIngestTally.add_failures(reconcile_snapshot(context))
      |> InventoryIngestTally.outcome(length(context.descriptors), metadata)
    end
  end

  def ingest(_payload, _status, _opts), do: :ok

  defp malformed_camera_descriptors_envelope?(payload) when is_map(payload) do
    details = details_payload_or_self(payload)

    invalid_descriptor_list?(payload) or
      (details != payload and invalid_descriptor_list?(details))
  end

  defp invalid_descriptor_list?(map) when is_map(map) do
    Enum.any?(["camera_descriptors", "cameraDescriptors", "cameras"], fn key ->
      case Map.fetch(map, key) do
        :error ->
          false

        {:ok, nil} ->
          false

        {:ok, []} ->
          false

        {:ok, list} when is_list(list) ->
          not Enum.any?(list, &is_map/1)

        {:ok, _other} ->
          true
      end
    end)
  end

  defp status_metadata(status) when is_map(status) do
    %{
      agent_id: Map.get(status, :agent_id) || Map.get(status, "agent_id"),
      assignment_id:
        get_in(status, [:plugin_provenance, "assignment_id"]) ||
          get_in(status, ["plugin_provenance", "assignment_id"])
    }
  end

  defp status_metadata(_status), do: %{agent_id: nil, assignment_id: nil}

  defp ingest_descriptor(%{@axis_identity_refused => true}, _context) do
    {:skipped_missing_identity, "hostname-derived axis camera id"}
  end

  defp ingest_descriptor(descriptor, context) do
    with {:ok, descriptor} <-
           resolve_descriptor_device_uid(
             descriptor,
             context.status,
             context.actor,
             context.resolve_device_uid
           ),
         {:ok, lifecycle} <-
           descriptor
           |> context.device_sync.(context.status, context.observed_at, context.actor)
           |> device_sync_lifecycle(),
         {:ok, source_attrs} <-
           normalize_source(
             descriptor,
             context.descriptors,
             context.payload,
             context.status,
             context.observed_at
           ),
         profiles = normalize_profiles(descriptor, context.observed_at),
         {:ok, source_record} <- context.source_upsert.(source_attrs, context.actor),
         :ok <-
           RetiredSourceObservation.settle(
             lifecycle,
             source_record,
             context.observed_at,
             context.actor
           ),
         :ok <-
           Enum.reduce_while(profiles, :ok, fn profile_attrs, :ok ->
             attrs = Map.put(profile_attrs, :camera_source_id, source_record.id)

             case context.profile_upsert.(attrs, context.actor) do
               {:ok, _profile} -> {:cont, :ok}
               {:error, reason} -> {:halt, {:error, reason}}
             end
           end) do
      {:applied, :ok}
    else
      {:observed_retired, _source_id} ->
        {:applied, :ok}

      {:skip, reason} ->
        Logger.debug("Skipping camera descriptor during inventory ingest: #{reason}")
        {:skipped_missing_identity, reason}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp build_ingest_context(payload, status, opts) do
    descriptors = extract_camera_descriptors_with_refusals(payload)

    %{
      payload: payload,
      status: status,
      actor: Keyword.get(opts, :actor, SystemActor.system(:camera_inventory_ingestor)),
      observed_at: Keyword.get(opts, :observed_at) || resolve_observed_at(payload, status),
      source_upsert: Keyword.get(opts, :source_upsert, &upsert_source/2),
      profile_upsert: Keyword.get(opts, :profile_upsert, &upsert_profile/2),
      device_sync: Keyword.get(opts, :device_sync, &screened_device_sync/4),
      resolve_device_uid: Keyword.get(opts, :resolve_device_uid, &default_resolve_device_uid/3),
      descriptors: descriptors,
      inventory_complete?:
        inventory_complete?(payload) and
          not Enum.any?(descriptors, &Map.get(&1, @axis_identity_refused, false))
    }
  end

  defp inventory_complete?(payload),
    do: value(details_payload_or_self(payload), ["inventory_complete"]) == true

  defp device_sync_lifecycle(:ok), do: {:ok, :live}
  defp device_sync_lifecycle(:device_deleted), do: {:ok, :device_deleted}
  defp device_sync_lifecycle(other), do: other

  # A camera whose device is deleted, or that is retired as device_deleted or
  # operator_removed, never reaches the device sync (RetiredSourceObservation).
  defp screened_device_sync(descriptor, status, observed_at, actor) do
    descriptor
    |> source_identity()
    |> RetiredSourceObservation.screen(descriptor_device_uid(descriptor), observed_at, actor)
    |> case do
      :live ->
        sync_device_inventory(descriptor, status, observed_at, actor)

      {:error, _reason} = error ->
        error

      withheld ->
        record_deleted_device(withheld, descriptor, status, observed_at, actor)
        withheld
    end
  end

  defp record_deleted_device(withheld, descriptor, status, observed_at, actor) do
    DeletedDeviceReports.record(
      withheld,
      %{
        device_uid: descriptor_device_uid(descriptor),
        observer_ref: provenance_assignment_id(status) || status_value(status, :agent_id),
        address: descriptor_ip(descriptor),
        hostname: descriptor_hostname(descriptor),
        mac: descriptor_mac(descriptor),
        observed_at: observed_at
      },
      actor
    )
  end

  defp reconcile_snapshot(%{inventory_complete?: true} = context) do
    case provenance_assignment_id(context.status) do
      nil ->
        []

      assignment_id ->
        reported = Enum.map(context.descriptors, &source_identity/1)
        opts = [actor: context.actor, now: context.observed_at]

        case InventoryReconciliation.reconcile(assignment_id, reported, opts) do
          {:ok, failures} ->
            failures

          {:error, reason} ->
            [%{vendor: nil, vendor_camera_id: nil, stage: :reconcile, reason: reason}]
        end
    end
  end

  defp reconcile_snapshot(_context), do: []

  @doc false
  # Profile metadata keeps only the allowlisted keys, so a new vendor key cannot
  # carry a stream secret into inventory. The stream secret scrub applies the same
  # filter to rows stored before it.
  @spec allowed_profile_metadata(map()) :: map()
  def allowed_profile_metadata(metadata) when is_map(metadata) do
    Map.filter(metadata, fn {key, _value} -> to_string(key) in @profile_metadata_keys end)
  end

  @doc """
  Extract normalized camera descriptors from a plugin result payload.
  """
  @spec extract_camera_descriptors(map()) :: [map()]
  def extract_camera_descriptors(payload) when is_map(payload) do
    payload
    |> extract_camera_descriptors_with_refusals()
    |> Enum.reject(&Map.get(&1, @axis_identity_refused, false))
  end

  def extract_camera_descriptors(_payload), do: []

  @doc """
  Camera descriptors an event may be correlated against, with the number of cameras the
  payload reported, refused ones included, so that a lone survivor of a batch is not taken
  for the payload's only camera.
  """
  @spec event_correlation_descriptors(map()) :: {[map()], non_neg_integer()}
  def event_correlation_descriptors(payload) when is_map(payload) do
    descriptors = extract_camera_descriptors_with_refusals(payload)

    {Enum.reject(descriptors, &Map.get(&1, @axis_identity_refused, false)), length(descriptors)}
  end

  def event_correlation_descriptors(_payload), do: {[], 0}

  defp extract_camera_descriptors_with_refusals(payload) do
    case explicit_camera_descriptors(payload) do
      [] ->
        payload
        |> details_payload_or_self()
        |> extract_details_camera_descriptors()

      direct_descriptors ->
        direct_descriptors
    end
  end

  defp explicit_camera_descriptors(map) do
    descriptors =
      map
      |> list_value(["camera_descriptors", "cameraDescriptors", "cameras"])
      |> Enum.filter(&is_map/1)

    device_info_identity =
      case descriptors do
        [_single] -> axis_device_info_identity(map_value(map, ["device_info"]) || %{})
        _ -> {nil, []}
      end

    Enum.map(descriptors, &apply_axis_camera_identity_rule(&1, device_info_identity))
  end

  # Axis plugin results that predate the identity rule named a serial-less camera by its host,
  # even a DNS name. Such an id is replaced by the identity the rule selects from what the
  # descriptor carries (its serial and MAC metadata, a device_uid MAC, then an IP endpoint),
  # with the device info of a single-camera payload, or refused.
  defp apply_axis_camera_identity_rule(descriptor, {device_info_serial, device_info_macs}) do
    {vendor, camera_id} = source_identity(descriptor)
    metadata = map_value(descriptor, ["metadata"]) || %{}

    host =
      first_present([
        string_value(descriptor, ["camera_host", "cameraHost", "host", "hostname"]),
        string_value(metadata, ["camera_host", "cameraHost", "host", "hostname"])
      ])

    if host_axis_camera_id?(vendor, camera_id, host) do
      device_uid = string_value(descriptor, @device_uid_keys)

      uid_mac =
        if blank?(device_uid) or same_host?(device_uid, host), do: [], else: [device_uid]

      serial = first_present([string_value(metadata, ["serial"]), device_info_serial])
      macs = [string_value(metadata, ["mac_address"]) | uid_mac] ++ device_info_macs
      endpoint = first_present([string_value(metadata, ["camera_endpoint"]), host])

      case axis_camera_id(serial, macs, endpoint) do
        nil ->
          Map.put(descriptor, @axis_identity_refused, true)

        id ->
          descriptor
          |> Map.drop(@camera_id_keys ++ @device_uid_keys)
          |> Map.merge(%{"camera_id" => id, "device_uid" => id})
      end
    else
      descriptor
    end
  end

  defp host_axis_camera_id?(vendor, camera_id, host) do
    String.downcase(vendor || "") == "axis" and not blank?(camera_id) and not blank?(host) and
      same_host?(camera_id, host)
  end

  defp same_host?(a, b), do: String.downcase(String.trim(a)) == String.downcase(String.trim(b))

  defp source_identity(descriptor) do
    {string_value(descriptor, ["vendor"]), string_value(descriptor, @camera_id_keys)}
  end

  defp normalize_source(descriptor, descriptors, payload, status, observed_at)
       when is_map(descriptor) do
    {vendor, vendor_camera_id} = source_identity(descriptor)

    device_uid = string_value(descriptor, @device_uid_keys)

    if blank?(device_uid) or blank?(vendor) or blank?(vendor_camera_id) do
      {:skip, "missing required camera identity fields"}
    else
      source_state = derive_source_state(descriptor, descriptors, payload, status, observed_at)

      # The gateway is only a routing hint: results projected from edge records
      # carry no gateway, and an upsert must not erase the stored one. The relay
      # path resolves the live control-session gateway when it opens a stream.
      assigned_gateway_id =
        string_value(descriptor, [
          "assigned_gateway_id",
          "assignedGatewayId",
          "gateway_id",
          "gatewayId"
        ]) || status[:gateway_id]

      {:ok,
       %{
         device_uid: device_uid,
         vendor: vendor,
         vendor_camera_id: vendor_camera_id,
         display_name: string_value(descriptor, ["display_name", "displayName", "name"]),
         assigned_agent_id:
           string_value(descriptor, [
             "assigned_agent_id",
             "assignedAgentId",
             "agent_id",
             "agentId"
           ]) || status[:agent_id],
         metadata: map_value(descriptor, ["metadata"]) || %{}
       }
       |> maybe_put(:assigned_gateway_id, assigned_gateway_id)
       |> maybe_put(:discovery_assignment_id, provenance_assignment_id(status))
       |> put_ptz_capabilities(descriptor)
       |> put_sensor_kind(descriptor)
       |> Map.merge(source_state)}
    end
  end

  defp put_ptz_capabilities(attrs, descriptor) do
    case PtzCapabilities.parse(value(descriptor, ["ptz"])) do
      {:ok, capabilities} -> Map.put(attrs, :ptz_capabilities, capabilities)
      :error -> attrs
    end
  end

  # A missing or unknown kind leaves the stored one as it is.
  defp put_sensor_kind(attrs, descriptor) do
    case value(descriptor, ["sensor_kind"]) do
      "camera" -> Map.put(attrs, :sensor_kind, :camera)
      "radar" -> Map.put(attrs, :sensor_kind, :radar)
      _missing_or_unknown -> attrs
    end
  end

  # The discovering assignment, from the host's provenance stamp only. A value that
  # is not a UUID is not an assignment id.
  defp provenance_assignment_id(status) do
    with %{"assignment_id" => assignment_id} <- PluginResultProvenance.from_status(status),
         {:ok, uuid} <- Ecto.UUID.cast(assignment_id) do
      uuid
    else
      _ -> nil
    end
  end

  # An older plugin reports a stream URL (already reduced on entry); a plugin that
  # saw the inventory address cutover key reports its origin. Either way only the
  # origin is kept.
  defp reported_origin(map, url_keys) do
    StreamAddressReduction.origin(string_value(map, @source_origin_keys)) ||
      StreamAddressReduction.origin(string_value(map, url_keys))
  end

  defp normalize_profiles(descriptor, observed_at) do
    camera_origin = reported_origin(descriptor, @source_url_keys)

    profiles =
      descriptor
      |> list_value(["stream_profiles", "streamProfiles", "profiles"])
      |> Enum.map(&normalize_profile(&1, camera_origin, observed_at))
      |> Enum.reject(&is_nil/1)

    case profiles do
      [] ->
        case normalize_default_profile(descriptor, camera_origin, observed_at) do
          nil -> []
          profile -> [profile]
        end

      _ ->
        profiles
    end
  end

  defp profile_name(profile) do
    first_present([
      string_value(profile, ["profile_name", "profileName", "name", "profile"]),
      string_value(profile, @profile_id_keys)
    ])
  end

  defp normalize_profile(profile, camera_origin, observed_at) when is_map(profile) do
    profile_name = profile_name(profile)

    if blank?(profile_name) do
      nil
    else
      %{
        profile_name: profile_name,
        vendor_profile_id: string_value(profile, @profile_id_keys),
        source_origin: reported_origin(profile, @profile_source_url_keys) || camera_origin,
        rtsp_transport: string_value(profile, ["rtsp_transport", "rtspTransport", "transport"]),
        codec_hint: string_value(profile, ["codec_hint", "codecHint", "codec"]),
        container_hint: string_value(profile, ["container_hint", "containerHint", "container"]),
        relay_eligible: boolean_value(profile, ["relay_eligible", "relayEligible"], true),
        last_seen_at: observed_at,
        metadata: normalize_profile_metadata(map_value(profile, ["metadata"]) || %{})
      }
    end
  end

  defp normalize_profile(_profile, _camera_origin, _observed_at), do: nil

  defp normalize_default_profile(descriptor, camera_origin, observed_at) do
    if is_nil(camera_origin) and
         blank?(string_value(descriptor, ["codec_hint", "codecHint", "codec"])) do
      nil
    else
      %{
        profile_name: "default",
        vendor_profile_id: string_value(descriptor, ["vendor_profile_id", "vendorProfileId"]),
        source_origin: camera_origin,
        rtsp_transport:
          string_value(descriptor, ["rtsp_transport", "rtspTransport", "transport"]),
        codec_hint: string_value(descriptor, ["codec_hint", "codecHint", "codec"]),
        container_hint:
          string_value(descriptor, ["container_hint", "containerHint", "container"]),
        relay_eligible: boolean_value(descriptor, ["relay_eligible", "relayEligible"], true),
        last_seen_at: observed_at,
        metadata:
          allowed_profile_metadata(
            map_value(descriptor, ["profile_metadata", "profileMetadata"]) || %{}
          )
      }
    end
  end

  defp extract_details_camera_descriptors(details) when is_map(details) do
    case explicit_camera_descriptors(details) do
      [] ->
        generic_descriptors = extract_enrichment_camera_descriptors(details)

        case generic_descriptors do
          [] -> infer_axis_camera_descriptors(details)
          _ -> generic_descriptors
        end

      detail_descriptors ->
        detail_descriptors
    end
  end

  defp upsert_source(attrs, actor) do
    attrs = keep_known_discovery_assignment(attrs, actor)

    with {:ok, attrs} <- preserve_source_local_metadata(attrs, actor) do
      Source.upsert_source(attrs, actor: actor)
    end
  end

  # A result can arrive after its assignment was deleted (edge records are
  # durable). Such an id is left out rather than failing the inventory upsert on
  # the foreign key.
  defp keep_known_discovery_assignment(%{discovery_assignment_id: id} = attrs, actor) do
    case Ash.get(PluginAssignment, id, actor: actor, not_found_error?: false) do
      {:ok, %PluginAssignment{}} -> attrs
      _missing_or_unreadable -> Map.delete(attrs, :discovery_assignment_id)
    end
  end

  defp keep_known_discovery_assignment(attrs, _actor), do: attrs

  defp upsert_profile(attrs, actor) do
    attrs
    |> preserve_profile_local_metadata(actor)
    |> StreamProfile.upsert_profile(actor: actor)
  end

  defp preserve_source_local_metadata(
         %{vendor: vendor, vendor_camera_id: vendor_camera_id} = attrs,
         actor
       )
       when is_binary(vendor) and is_binary(vendor_camera_id) do
    stored =
      Source
      |> Ash.Query.filter(expr(vendor == ^vendor and vendor_camera_id == ^vendor_camera_id))
      |> Ash.read_one(actor: actor)

    preserve_source_metadata(attrs, stored)
  end

  defp preserve_source_local_metadata(attrs, _actor), do: {:ok, attrs}

  defp preserve_profile_local_metadata(
         %{camera_source_id: camera_source_id, profile_name: profile_name} = attrs,
         actor
       )
       when is_binary(camera_source_id) and is_binary(profile_name) do
    existing_metadata =
      StreamProfile
      |> Ash.Query.filter(
        expr(camera_source_id == ^camera_source_id and profile_name == ^profile_name)
      )
      |> Ash.read_one(actor: actor)
      |> existing_metadata()

    Map.update(
      attrs,
      :metadata,
      existing_metadata || %{},
      &merge_local_relay_metadata(existing_metadata, &1)
    )
  end

  defp preserve_profile_local_metadata(attrs, _actor), do: attrs

  defp existing_metadata({:ok, %{metadata: metadata}}) when is_map(metadata), do: metadata
  defp existing_metadata(_result), do: nil

  # A camera source that cannot be read fails the upsert, so its saved metadata
  # is never replaced by the plugin's.
  @doc false
  def preserve_source_metadata(attrs, stored) do
    with {:ok, _record} <- stored do
      existing = existing_metadata(stored)
      merge = &merge_local_source_metadata(existing, &1)
      {:ok, Map.update(attrs, :metadata, existing || %{}, merge)}
    end
  end

  @doc false
  def merge_local_relay_metadata(existing_metadata, incoming_metadata) do
    incoming = if is_map(incoming_metadata), do: incoming_metadata, else: %{}
    existing = if is_map(existing_metadata), do: existing_metadata, else: %{}

    Enum.reduce(@local_relay_metadata_keys, incoming, fn {string_key, atom_key}, acc ->
      if metadata_has_key?(acc, string_key, atom_key) do
        acc
      else
        case metadata_value(existing, string_key, atom_key) do
          nil -> acc
          value -> Map.put(acc, string_key, value)
        end
      end
    end)
  end

  # An operator saves detection zones and timeline visibility preferences on the
  # camera source, so a plugin's report never replaces them, and cleared values
  # stay cleared.
  @doc false
  def merge_local_source_metadata(existing_metadata, incoming_metadata) do
    merged = merge_local_relay_metadata(existing_metadata, incoming_metadata)

    Enum.reduce(["detection_roi_grid", "timeline_visibility"], merged, fn key, acc ->
      case existing_metadata do
        %{^key => value} -> Map.put(acc, key, value)
        _ -> acc
      end
    end)
  end

  defp metadata_has_key?(metadata, string_key, atom_key) do
    Map.has_key?(metadata, string_key) or Map.has_key?(metadata, atom_key)
  end

  defp metadata_value(metadata, string_key, atom_key) do
    Map.get(metadata, string_key) || Map.get(metadata, atom_key)
  end

  defp sync_device_inventory(descriptor, status, observed_at, actor) when is_map(descriptor) do
    case build_device_inventory_attrs(descriptor, status, observed_at) do
      {:ok, device_uid, attrs} ->
        with :ok <- upsert_device_inventory(device_uid, attrs, actor) do
          capture_availability(device_uid, descriptor, status, observed_at)
        end

      :skip ->
        :ok
    end
  end

  defp build_device_inventory_attrs(descriptor, status, observed_at) do
    device_uid = descriptor_device_uid(descriptor)

    if blank?(device_uid) do
      :skip
    else
      {:ok, device_uid,
       maybe_put(
         %{
           uid: device_uid,
           type: "camera",
           type_id: 7,
           name:
             first_present([
               string_value(descriptor, ["display_name", "displayName", "name"]),
               descriptor_vendor_camera_id(descriptor),
               device_uid
             ]),
           hostname: descriptor_hostname(descriptor),
           ip: descriptor_ip(descriptor),
           mac: descriptor_mac(descriptor),
           vendor_name: string_value(descriptor, ["vendor"]),
           model: descriptor_model(descriptor),
           discovery_sources: [@camera_discovery_source],
           is_managed: true,
           is_active: true,
           last_seen_time: observed_at,
           metadata:
             %{}
             |> maybe_put("camera_vendor_camera_id", descriptor_vendor_camera_id(descriptor))
             |> maybe_put("camera_host", descriptor_hostname(descriptor))
             |> maybe_put("camera_metadata", map_value(descriptor, ["metadata"]))
         },
         :is_available,
         descriptor_available?(descriptor, status)
       )}
    end
  end

  defp upsert_device_inventory(device_uid, attrs, actor) do
    descriptor_hostname = attrs.hostname
    attrs = enrich_camera_device_attrs(device_uid, attrs, actor)

    case get_device_by_uid(device_uid, true, actor) do
      {:ok, nil} ->
        create_camera_device_with_claim(device_uid, attrs, descriptor_hostname, actor)

      {:ok, %Device{} = device} ->
        merged_attrs =
          device
          |> merge_camera_device_attrs(attrs)
          |> then(&enrich_camera_device_attrs(device_uid, &1, actor))

        with {:ok, update_attrs} <- resolve_camera_ip_claim(device_uid, merged_attrs, actor) do
          update_camera_device(device, update_attrs, actor)
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp create_camera_device_with_claim(device_uid, attrs, descriptor_hostname, actor) do
    {create_attrs, conflicting_ip_device} = prepare_camera_ip_claim(device_uid, attrs, actor)
    {ranked, provenance} = camera_ranked_attrs(attrs)

    create_attrs =
      create_attrs
      |> Map.merge(Map.take(ranked, [:name, :vendor_name, :model]))
      |> Map.put(:attribute_provenance, provenance)

    [Device, DeviceAliasState]
    |> NotificationQueue.transact(fn ->
      with {:ok, created} <-
             Device
             |> Ash.Changeset.for_create(:create, create_attrs, actor: actor)
             |> Ash.create() do
        finalize_camera_ip_claim(device_uid, attrs, conflicting_ip_device, created, actor)
      end
    end)
    |> case do
      {:ok, %Device{} = written} ->
        register_camera_identifiers(device_uid, attrs, actor)
        maybe_record_hostname_review(written, descriptor_hostname, attrs.ip, actor)
        :ok

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp get_device_by_uid(device_uid, include_deleted, actor) do
    case Device.get_by_uid(device_uid, include_deleted, actor: actor) do
      {:error, reason} ->
        if ash_not_found?(reason), do: {:ok, nil}, else: {:error, reason}

      result ->
        result
    end
  end

  defp update_camera_device(device, attrs, actor) do
    case {device, attrs} do
      {%Device{} = device, attrs} when is_map(attrs) ->
        if camera_classified_device?(device) do
          update_camera_device_attrs(device, attrs, actor)
        else
          Logger.warning(
            "Skipping camera inventory update for non-camera device #{device.uid}; descriptor identity resolved to an existing #{device.type || "device"}"
          )

          :ok
        end

      {%Device{} = device, target_uid} when is_binary(target_uid) ->
        # Tolerate older ingest paths that passed the target uid instead of attrs after
        # an IP-claim merge. Re-read the canonical camera row and continue with its
        # merged state rather than failing the whole ingest.
        with {:ok, %Device{} = target_device} <-
               Device.get_by_uid(target_uid, false, actor: actor) do
          target_device
          |> camera_device_update_attrs()
          |> then(&merge_camera_device_attrs(device, &1))
          |> then(&update_camera_device(target_device, &1, actor))
        end

      _ ->
        {:error, {:invalid_camera_update_target, device, attrs}}
    end
  end

  defp update_camera_device_attrs(device, attrs, actor) do
    case {device, attrs} do
      {%Device{} = device, attrs} when is_map(attrs) ->
        case update_camera_device_attrs_in_tx(device, attrs, actor) do
          {:ok, _updated} ->
            if camera_classified_device?(device) do
              register_camera_identifiers(device.uid, attrs, actor)
            end

            :ok

          {:error, reason} ->
            {:error, reason}
        end

      _ ->
        {:error, {:invalid_camera_update_target, device, attrs}}
    end
  end

  defp update_camera_device_attrs_in_tx(%Device{} = device, attrs, actor) do
    NotificationQueue.transact([Device, DeviceAliasState], fn ->
      write_camera_device_attrs(device, attrs, actor)
    end)
  end

  defp write_camera_device_attrs(%Device{} = device, attrs, actor) do
    with {:ok, locked} <- lock_camera_device(device.uid, actor),
         held = held_device_address(locked),
         # The descriptor's availability goes to the compatibility table, not the
         # device row (merged availability, LegacyWrites).
         update_attrs =
           locked
           |> camera_device_update_attrs(attrs)
           |> LegacyWrites.route_attrs(locked.uid),
         {:ok, updated} <-
           locked
           |> Ash.Changeset.for_update(:update, update_attrs, actor: actor)
           |> Ash.update(),
         :ok <- write_ranked_camera_attrs(locked, attrs),
         :ok <-
           held
           |> Aliases.replaced_addresses(%{})
           |> Aliases.retain_replaced_addresses(actor) do
      updated
    end
  end

  defp lock_camera_device(uid, actor) do
    Device
    |> Ash.Query.for_read(:read, %{}, actor: actor)
    |> Ash.Query.filter(uid == ^uid)
    |> Ash.Query.lock("FOR NO KEY UPDATE")
    |> Ash.read_one(actor: actor)
    |> case do
      {:ok, %Device{} = locked} -> {:ok, locked}
      {:ok, nil} -> {:error, {:camera_device_not_found, uid}}
      {:error, _} = error -> error
    end
  end

  defp held_device_address(%Device{uid: uid, ip: ip, partition: partition, deleted_at: nil})
       when is_binary(ip) do
    if AliasPolicy.valid_alias_ip?(ip) do
      %{uid => %{ip: ip, partition: partition}}
    else
      %{}
    end
  end

  defp held_device_address(_device), do: %{}

  defp camera_device_update_attrs(%Device{} = device, attrs) when is_map(attrs) do
    common_attrs =
      maybe_put(
        %{
          discovery_sources:
            merge_discovery_sources(device.discovery_sources, attrs.discovery_sources),
          metadata: merge_device_metadata(device.metadata, attrs.metadata),
          last_seen_time: attrs.last_seen_time
        },
        :is_available,
        Map.get(attrs, :is_available)
      )

    if camera_classified_device?(device) do
      common_attrs
      |> Map.merge(%{
        mac: attrs.mac,
        gateway_id: nil,
        agent_id: nil
      })
      |> put_camera_primary_ip(device, attrs.ip)
    else
      common_attrs
    end
  end

  # The descriptor's address replaces the camera's primary only through the shared keep
  # decision, which records the camera inventory as its source
  # (`DeviceWrites.direct_primary_ip_attrs/4`); otherwise the stored one stays. A
  # descriptor with no address (or one withheld as contested) still clears it.
  defp put_camera_primary_ip(update_attrs, _device, nil), do: Map.put(update_attrs, :ip, nil)

  defp put_camera_primary_ip(update_attrs, %Device{} = device, ip) do
    Map.merge(
      update_attrs,
      DeviceWrites.direct_primary_ip_attrs(device, ip, @camera_ip_source, DateTime.utc_now())
    )
  end

  # The camera inventory is platform inventory for the identity it reports
  # (fix-device-attribute-source-precedence, decision 13): its name, vendor /
  # model, camera type and management_device_id -- including the clear to none --
  # go through the same ranked decision as every other writer, so a mapper or
  # census pass over an SNMP-polled camera cannot replace them, and the mapper's
  # management-parent fill cannot undo the clear.
  defp write_ranked_camera_attrs(%Device{} = device, attrs) do
    if camera_classified_device?(device) do
      {ranked, provenance} = camera_ranked_attrs(attrs)
      RankedAttributeWrite.write(device.uid, ranked, provenance)
    else
      :ok
    end
  end

  defp camera_ranked_attrs(attrs) do
    {vendor_name, model} =
      if Enrichment.not_vendor_evidence?(attrs.vendor_name),
        do: {nil, nil},
        else: {attrs.vendor_name, attrs.model}

    # The uid is the descriptor's last-resort name, not a name the inventory
    # reported, so it is not written as a platform-inventory name.
    name = if attrs.name == Map.get(attrs, :uid), do: nil, else: attrs.name

    ranked = %{
      name: name,
      hostname: attrs.hostname,
      vendor_name: vendor_name,
      model: model,
      type: "camera",
      type_id: 7,
      management_device_id: nil
    }

    provenance =
      %{
        "name" => if(not blank?(name) or not blank?(attrs.hostname), do: :platform_inventory),
        "vendor" => if(not blank?(vendor_name) or not blank?(model), do: :hardware),
        "type" => :platform_inventory,
        "management_device_id" => :platform_inventory
      }
      |> Enum.reject(fn {_group, tier} -> is_nil(tier) end)
      |> Map.new(fn {group, tier} ->
        {group, AttributeStrength.tag(group, tier, @camera_discovery_source)}
      end)

    {ranked, provenance}
  end

  defp camera_classified_device?(%Device{} = device) do
    device.type == "camera" or device.type_id == 7
  end

  defp prepare_camera_ip_claim(device_uid, attrs, actor)
       when is_binary(device_uid) and is_map(attrs) do
    case camera_ip_conflict(device_uid, attrs, actor) do
      {:ok, nil} ->
        {attrs, nil}

      {:ok, %Device{} = device} ->
        {%{attrs | ip: nil}, device}

      {:error, {:ip_conflict, _device_uid, _ip}} ->
        {%{attrs | ip: nil}, nil}

      {:error, _reason} ->
        {attrs, nil}
    end
  end

  defp prepare_camera_ip_claim(_device_uid, attrs, _actor), do: {attrs, nil}

  defp finalize_camera_ip_claim(_device_uid, _attrs, nil, %Device{} = created, _actor),
    do: created

  defp finalize_camera_ip_claim(device_uid, attrs, %Device{} = conflict, _created, actor)
       when is_binary(device_uid) and is_map(attrs) do
    with :ok <- claim_conflicting_device_ip(conflict, device_uid, attrs, actor),
         {:ok, %Device{} = device} <- Device.get_by_uid(device_uid, false, actor: actor) do
      write_camera_device_attrs(device, attrs, actor)
    end
  end

  defp resolve_camera_ip_claim(device_uid, attrs, actor)
       when is_binary(device_uid) and is_map(attrs) do
    case camera_ip_conflict(device_uid, attrs, actor) do
      {:ok, nil} ->
        {:ok, attrs}

      {:ok, %Device{} = device} ->
        with :ok <- claim_conflicting_device_ip(device, device_uid, attrs, actor) do
          {:ok, attrs}
        end

      {:error, {:ip_conflict, _device_uid, _ip}} ->
        {:ok, %{attrs | ip: nil}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp resolve_camera_ip_claim(_device_uid, attrs, _actor), do: {:ok, attrs}

  defp claim_conflicting_device_ip(%Device{} = conflict, device_uid, attrs, actor)
       when is_binary(device_uid) and is_map(attrs) do
    case IdentityReconciler.merge_devices(conflict.uid, device_uid,
           actor: actor,
           reason: "camera_ip_claim",
           details: %{
             source: "camera_inventory",
             camera_ip: attrs.ip,
             camera_mac: attrs.mac,
             camera_vendor: attrs.vendor_name,
             from_device_ip: conflict.ip,
             from_device_hostname: conflict.hostname
           }
         ) do
      :ok -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp camera_ip_conflict(device_uid, attrs, actor)
       when is_binary(device_uid) and is_map(attrs) do
    case Map.get(attrs, :ip) do
      ip when is_binary(ip) and ip != "" ->
        case list_devices_by_ip(ip, actor) do
          {:ok, devices} ->
            devices
            |> Enum.reject(&(&1.uid == device_uid))
            |> resolve_camera_ip_conflict(ip, attrs, actor)

          {:error, reason} ->
            {:error, reason}
        end

      _ ->
        {:ok, nil}
    end
  end

  defp camera_ip_conflict(_device_uid, _attrs, _actor), do: {:ok, nil}

  defp list_devices_by_ip(ip, actor) when is_binary(ip) and ip != "" do
    Device
    |> Ash.Query.for_read(:by_ip, %{ip: ip, include_deleted: false})
    |> Ash.read(actor: actor)
    |> Page.unwrap()
  end

  defp list_devices_by_ip(_ip, _actor), do: {:ok, []}

  defp resolve_camera_ip_conflict([], _ip, _attrs, _actor), do: {:ok, nil}

  defp resolve_camera_ip_conflict(devices, ip, attrs, actor) when is_list(devices) do
    case Enum.filter(devices, &claimable_camera_ip_conflict?(&1, attrs, actor)) do
      [] ->
        device =
          Enum.max_by(devices, &camera_ip_conflict_score/1, fn -> nil end)

        case device do
          nil -> {:ok, nil}
          %Device{} = conflict -> {:error, {:ip_conflict, conflict.uid, ip}}
        end

      claimable ->
        {:ok, Enum.max_by(claimable, &camera_ip_conflict_score/1)}
    end
  end

  defp claimable_camera_ip_conflict?(%Device{type: "camera"} = device, attrs, _actor) do
    same_camera_identity?(device, attrs)
  end

  defp claimable_camera_ip_conflict?(%Device{} = device, _attrs, actor) do
    not IdentityReconciler.service_device_id?(device.uid) and
      not agent_managed_device?(device) and
      not device_has_strong_identifiers?(device.uid, actor)
  end

  defp agent_managed_device?(%Device{} = device) do
    not blank?(device.agent_id) or
      Enum.any?(device.discovery_sources || [], &(&1 in ["agent", "sysmon", "system_monitor"]))
  end

  defp same_camera_identity?(%Device{} = device, attrs) when is_map(attrs) do
    same_present_value?(camera_vendor_camera_id(device), camera_vendor_camera_id(attrs)) or
      same_present_value?(normalize_mac(device.mac), normalize_mac(Map.get(attrs, :mac)))
  end

  defp same_camera_identity?(_device, _attrs), do: false

  defp same_present_value?(left, right) do
    not blank?(left) and not blank?(right) and left == right
  end

  defp camera_vendor_camera_id(%Device{} = device) do
    device.metadata
    |> metadata_map()
    |> map_value(["camera_vendor_camera_id"])
    |> normalize_identifier_component()
  end

  defp camera_vendor_camera_id(attrs) when is_map(attrs) do
    attrs
    |> Map.get(:metadata)
    |> metadata_map()
    |> map_value(["camera_vendor_camera_id"])
    |> normalize_identifier_component()
  end

  defp metadata_map(value) when is_map(value), do: value
  defp metadata_map(_value), do: %{}

  defp camera_ip_conflict_score(%Device{} = device) do
    {
      claimable_ip_placeholder_priority(device),
      if String.starts_with?(device.uid || "", "sweep-") do
        0
      else
        1
      end,
      count_present([device.mac, device.hostname]),
      device.modified_time || device.last_seen_time || ~U[1970-01-01 00:00:00Z]
    }
  end

  defp claimable_ip_placeholder_priority(%Device{} = device) do
    case Map.get(device.metadata || %{}, "identity_state") do
      "provisional" -> 2
      _ -> 1
    end
  end

  defp device_has_strong_identifiers?(device_uid, actor) when is_binary(device_uid) do
    DeviceIdentifier
    |> Ash.Query.for_read(:by_device, %{device_id: device_uid})
    |> Ash.Query.filter(
      identifier_type in [:agent_id, :armis_device_id, :integration_id, :netbox_device_id, :mac]
    )
    |> Ash.read(actor: actor)
    |> Page.unwrap()
    |> case do
      {:ok, identifiers} -> identifiers != []
      _ -> false
    end
  rescue
    _ -> false
  end

  defp device_has_strong_identifiers?(_device_uid, _actor), do: false

  defp merge_camera_device_attrs(%Device{} = existing, attrs) when is_map(attrs) do
    %{
      attrs
      | ip: prefer_non_empty(attrs.ip, existing.ip),
        mac: prefer_non_empty(attrs.mac, existing.mac),
        hostname: prefer_non_empty(attrs.hostname, existing.hostname),
        name: prefer_non_empty(attrs.name, existing.name),
        vendor_name: prefer_non_empty(attrs.vendor_name, existing.vendor_name),
        model: prefer_non_empty(attrs.model, existing.model)
    }
  end

  defp camera_device_update_attrs(%Device{} = device) do
    %{
      name: device.name,
      hostname: device.hostname,
      ip: device.ip,
      mac: device.mac,
      vendor_name: device.vendor_name,
      model: device.model,
      discovery_sources: device.discovery_sources || [],
      is_managed: device.is_managed,
      is_available: device.is_available,
      metadata: device.metadata || %{},
      last_seen_time: device.last_seen_time
    }
  end

  defp enrich_camera_device_attrs(device_uid, attrs, actor)
       when is_binary(device_uid) and is_map(attrs) do
    with mac when is_binary(mac) and mac != "" <- Map.get(attrs, :mac),
         {:ok, peer} <- find_inventory_peer_by_mac(mac, device_uid, actor) do
      %{
        attrs
        | ip: prefer_non_empty(attrs.ip, peer.ip),
          hostname: prefer_non_empty(attrs.hostname, peer.hostname),
          vendor_name: prefer_non_empty(attrs.vendor_name, peer.vendor_name),
          model: prefer_non_empty(attrs.model, peer.model)
      }
    else
      _ -> attrs
    end
  end

  defp enrich_camera_device_attrs(_device_uid, attrs, _actor), do: attrs

  defp find_inventory_peer_by_mac(mac, device_uid, actor)
       when is_binary(mac) and mac != "" and is_binary(device_uid) do
    with {:ok, devices} <-
           read_inventory_peers_by_mac(mac_lookup_candidates(mac), device_uid, actor) do
      select_inventory_peer(devices)
    end
  rescue
    error ->
      Logger.warning(
        "Failed to enrich camera inventory from peer MAC #{mac}: #{Exception.message(error)}"
      )

      {:error, :lookup_failed}
  end

  defp find_inventory_peer_by_mac(_mac, _device_uid, _actor), do: {:error, :invalid_mac}

  defp read_inventory_peers_by_mac(mac_candidates, device_uid, actor)
       when is_list(mac_candidates) and mac_candidates != [] do
    Device
    |> Ash.Query.for_read(:read)
    |> Ash.Query.filter(
      mac in ^mac_candidates and uid != ^device_uid and (not is_nil(ip) or not is_nil(hostname))
    )
    |> Ash.read(actor: actor)
    |> Page.unwrap()
    |> case do
      {:ok, devices} when is_list(devices) -> {:ok, devices}
      _ -> {:error, :not_found}
    end
  end

  defp read_inventory_peers_by_mac(_mac_candidates, _device_uid, _actor),
    do: {:error, :invalid_mac}

  defp select_inventory_peer(devices) when is_list(devices) do
    case Enum.max_by(devices, &camera_inventory_peer_score/1, fn -> nil end) do
      %Device{} = device -> {:ok, device}
      nil -> {:error, :not_found}
    end
  end

  defp camera_inventory_peer_score(%Device{} = device) do
    camera_type_penalty =
      case device.type do
        "camera" -> 0
        _ -> 1
      end

    {
      camera_type_penalty,
      count_present([device.ip, device.hostname, device.vendor_name, device.model]),
      device.last_seen_time || ~U[1970-01-01 00:00:00Z]
    }
  end

  defp count_present(values) when is_list(values) do
    Enum.count(values, &(not blank?(&1)))
  end

  defp normalize_mac(nil), do: nil

  defp normalize_mac(mac) when is_binary(mac) do
    case IdentityReconciler.normalize_mac(mac) do
      "" -> nil
      normalized -> normalized
    end
  end

  defp normalize_mac(_value), do: nil

  defp mac_lookup_candidates(mac) when is_binary(mac) do
    trimmed = String.trim(mac)
    normalized = normalize_mac(trimmed)

    colonized =
      case normalized do
        value when is_binary(value) and byte_size(value) == 12 ->
          value
          |> String.codepoints()
          |> Enum.chunk_every(2)
          |> Enum.map_join(":", &Enum.join/1)

        _ ->
          nil
      end

    [trimmed, normalized, colonized]
    |> Enum.reject(&blank?/1)
    |> Enum.uniq()
  end

  defp register_camera_identifiers(device_uid, attrs, actor)
       when is_binary(device_uid) and is_map(attrs) do
    ids =
      %{}
      |> maybe_put("mac", attrs.mac)
      |> maybe_put("integration_id", camera_integration_id(attrs))
      |> maybe_put("ip", attrs.ip)

    case ids do
      map when map_size(map) == 0 ->
        :ok

      map ->
        case IdentityReconciler.register_identifiers(device_uid, map, actor: actor) do
          :ok ->
            :ok

          {:error, reason} ->
            Logger.warning(
              "Failed to register camera identifiers for #{device_uid}: #{inspect(reason)}"
            )

            :ok
        end
    end
  end

  defp register_camera_identifiers(_device_uid, _attrs, _actor), do: :ok

  defp camera_integration_id(attrs) when is_map(attrs) do
    vendor = normalize_identifier_component(attrs.vendor_name)

    vendor_camera_id =
      attrs
      |> Map.get(:metadata, %{})
      |> map_value(["camera_vendor_camera_id"])
      |> normalize_identifier_component()

    if blank?(vendor) or blank?(vendor_camera_id) do
      nil
    else
      "#{vendor}:camera:#{vendor_camera_id}"
    end
  end

  defp normalize_identifier_component(value) when is_binary(value) do
    value
    |> String.trim()
    |> case do
      "" -> nil
      normalized -> normalized
    end
  end

  defp normalize_identifier_component(value) when is_atom(value),
    do: value |> Atom.to_string() |> normalize_identifier_component()

  defp normalize_identifier_component(_value), do: nil

  defp merge_discovery_sources(existing_sources, incoming_sources) do
    existing_sources =
      case existing_sources do
        sources when is_list(sources) -> sources
        _ -> []
      end

    incoming_sources =
      case incoming_sources do
        sources when is_list(sources) -> sources
        _ -> []
      end

    existing_sources
    |> Kernel.++(incoming_sources)
    |> Enum.reject(&blank?/1)
    |> Enum.uniq()
  end

  defp merge_device_metadata(existing, incoming) do
    existing =
      case existing do
        value when is_map(value) -> value
        _ -> %{}
      end

    incoming =
      case incoming do
        value when is_map(value) -> value
        _ -> %{}
      end

    Map.merge(existing, incoming)
  end

  defp prefer_non_empty(new_value, old_value) when new_value in [nil, ""], do: old_value
  defp prefer_non_empty(new_value, _old_value), do: new_value

  # Availability evidence is the camera manager's reported status only. A descriptor
  # with no status still writes is_available through the legacy fallback
  # (descriptor_available?/2), but it is no evidence.
  defp capture_availability(device_uid, descriptor, status, observed_at) do
    case descriptor_availability_state(descriptor) do
      nil ->
        :ok

      state ->
        Availability.capture([
          %{
            device_uid: device_uid,
            source_kind: "camera",
            source_instance: status_value(status, :assignment_id),
            reporter_agent_id: status_value(status, :agent_id),
            state: state,
            observed_at: observed_at,
            detail: %{"availability_status" => descriptor_status(descriptor)}
          }
        ])
    end
  end

  @doc false
  def descriptor_availability_state(descriptor) do
    case descriptor_status(descriptor) do
      "unavailable" -> :down
      status when status in ["degraded", "available"] -> :up
      _ -> nil
    end
  end

  defp descriptor_status(descriptor),
    do: string_value(descriptor, ["availability_status", "availabilityStatus"])

  defp status_value(status, key) when is_map(status) do
    case Map.get(status, key) || Map.get(status, to_string(key)) do
      value when is_binary(value) -> value
      _ -> nil
    end
  end

  defp status_value(_status, _key), do: nil

  defp descriptor_available?(descriptor, status) do
    case string_value(descriptor, ["availability_status", "availabilityStatus"]) do
      "unavailable" -> false
      "degraded" -> true
      "available" -> true
      _ -> Map.get(status, :available, true)
    end
  end

  defp descriptor_vendor_camera_id(descriptor) when is_map(descriptor) do
    string_value(descriptor, [
      "vendor_camera_id",
      "vendorCameraId",
      "camera_id",
      "cameraId",
      "id"
    ])
  end

  defp descriptor_model(descriptor) when is_map(descriptor) do
    camera = map_value(descriptor, ["camera"]) || %{}

    first_present([
      string_value(camera, ["model", "model_key", "modelKey", "name"]),
      string_value(descriptor, ["model"])
    ])
  end

  defp derive_source_state(descriptor, descriptors, payload, status, observed_at) do
    matched_events = matching_camera_events(descriptor, descriptors, payload)
    latest_event = latest_camera_event(matched_events)

    %{}
    |> maybe_put(
      :availability_status,
      event_availability_status(latest_event) || descriptor_status(descriptor) ||
        status_availability(status, payload)
    )
    |> maybe_put(
      :availability_reason,
      event_availability_reason(latest_event) || status_availability_reason(payload)
    )
    |> maybe_put(:last_activity_at, event_time(latest_event))
    |> maybe_put(:last_event_at, event_time(latest_event))
    |> maybe_put(:last_event_type, event_type(latest_event))
    |> maybe_put(:last_event_message, event_message(latest_event, observed_at))
  end

  defp matching_camera_events(descriptor, descriptors, payload) do
    events = extract_events(payload)

    cond do
      events == [] ->
        []

      length(descriptors) == 1 ->
        events

      true ->
        Enum.filter(events, &camera_event_matches_descriptor?(&1, descriptor))
    end
  end

  defp extract_events(payload) when is_map(payload) do
    payload
    |> list_value(["events"])
    |> Enum.filter(&is_map/1)
  end

  defp latest_camera_event(events) when is_list(events) do
    Enum.max_by(events, &event_sort_key/1, fn -> nil end)
  end

  defp camera_event_matches_descriptor?(event, descriptor)
       when is_map(event) and is_map(descriptor) do
    device = map_value(event, ["device"]) || %{}
    unmapped = map_value(event, ["unmapped"]) || %{}

    identities =
      Enum.reject(
        [
          string_value(device, ["uid", "device_uid", "deviceUid"]),
          string_value(device, ["name", "camera_id", "cameraId"]),
          string_value(unmapped, [
            "camera_source_id",
            "camera_device_uid",
            "camera_id",
            "cameraId"
          ])
        ],
        &blank?/1
      )

    device_uid =
      string_value(descriptor, [
        "device_uid",
        "deviceUid",
        "device_id",
        "deviceId",
        "canonical_device_id",
        "canonicalDeviceId",
        "uid"
      ])

    vendor_camera_id =
      string_value(descriptor, [
        "vendor_camera_id",
        "vendorCameraId",
        "camera_id",
        "cameraId",
        "id"
      ])

    Enum.any?(identities, &(&1 in [device_uid, vendor_camera_id]))
  end

  defp event_sort_key(event) do
    event
    |> event_time()
    |> case do
      %DateTime{} = dt -> DateTime.to_unix(dt, :microsecond)
      _ -> 0
    end
  end

  defp event_time(nil), do: nil

  defp event_time(event) when is_map(event) do
    event
    |> value(["time", "observed_at", "observedAt"])
    |> case do
      nil -> nil
      value -> DateTime.truncate(FieldParser.parse_timestamp(value), :microsecond)
    end
  end

  defp event_type(nil), do: nil

  defp event_type(event) when is_map(event) do
    event_topic(event) ||
      string_value(event, ["activity_name", "activityName", "type_name", "typeName"]) ||
      string_value(event, ["message"])
  end

  defp event_message(nil, _observed_at), do: nil

  defp event_message(event, observed_at) when is_map(event) do
    string_value(event, ["message"]) ||
      event_topic(event) ||
      "Camera activity observed at #{DateTime.to_iso8601(observed_at)}"
  end

  defp event_topic(event) when is_map(event) do
    event
    |> map_value(["unmapped"])
    |> case do
      nil ->
        nil

      unmapped ->
        unmapped
        |> map_value(["axis_ws_payload"])
        |> case do
          nil ->
            nil

          axis_payload ->
            axis_payload
            |> value(["params"])
            |> map_value(["notification"])
            |> string_value(["topic"])
        end
    end
  end

  defp event_availability_status(nil), do: nil

  defp event_availability_status(event) when is_map(event) do
    text =
      [event_topic(event), string_value(event, ["message", "status", "status_detail"])]
      |> Enum.reject(&blank?/1)
      |> Enum.join(" ")
      |> String.downcase()

    cond do
      text == "" ->
        nil

      String.contains?(text, [
        "video lost",
        "videolost",
        "offline",
        "disconnect",
        "unavailable",
        "signal lost"
      ]) ->
        "unavailable"

      String.contains?(text, ["restored", "online", "reconnect", "connected", "available"]) ->
        "available"

      String.contains?(text, ["warning", "degraded", "tamper"]) ->
        "degraded"

      true ->
        nil
    end
  end

  defp event_availability_reason(nil), do: nil

  defp event_availability_reason(event) when is_map(event) do
    string_value(event, ["message", "status_detail"]) || event_topic(event)
  end

  defp status_availability(status, payload) do
    normalized_status_availability(status) ||
      case string_value(payload, ["status"]) do
        "OK" -> "available"
        "WARNING" -> "degraded"
        "CRITICAL" -> "unavailable"
        "UNKNOWN" -> "unavailable"
        _ -> nil
      end
  end

  defp normalized_status_availability(%{available: value}) when is_boolean(value),
    do: Map.fetch!(@status_availability_labels, value)

  defp normalized_status_availability(status) when is_map(status), do: nil
  defp normalized_status_availability(_status), do: nil

  defp status_availability_reason(payload) do
    string_value(payload, ["summary", "message"]) ||
      payload
      |> details_payload()
      |> string_value(["collection_error"])
  end

  defp resolve_observed_at(payload, status) do
    candidate =
      value(payload, ["observed_at", "observedAt"]) ||
        status[:agent_timestamp] ||
        status[:timestamp]

    case candidate do
      %DateTime{} = dt ->
        DateTime.truncate(dt, :microsecond)

      value when is_binary(value) ->
        case DateTime.from_iso8601(value) do
          {:ok, dt, _offset} -> DateTime.truncate(dt, :microsecond)
          _ -> DateTime.truncate(DateTime.utc_now(), :microsecond)
        end

      _ ->
        DateTime.truncate(DateTime.utc_now(), :microsecond)
    end
  end

  defp value(map, keys) when is_map(map) and is_list(keys) do
    Enum.reduce_while(keys, nil, fn key, _acc ->
      cond do
        Map.has_key?(map, key) and not is_nil(Map.get(map, key)) ->
          {:halt, Map.get(map, key)}

        Map.has_key?(map, to_string(key)) and not is_nil(Map.get(map, to_string(key))) ->
          {:halt, Map.get(map, to_string(key))}

        true ->
          {:cont, nil}
      end
    end)
  end

  defp value(_map, _keys), do: nil

  defp details_payload(payload) when is_map(payload) do
    case value(payload, ["details"]) do
      value when is_map(value) ->
        value

      value when is_binary(value) ->
        case Jason.decode(value) do
          {:ok, decoded} when is_map(decoded) -> decoded
          _ -> nil
        end

      _ ->
        nil
    end
  end

  defp details_payload_or_self(payload) when is_map(payload) do
    details_payload(payload) || payload
  end

  defp string_value(map, keys) do
    case value(map, keys) do
      nil -> nil
      value when is_binary(value) -> String.trim(value)
      value when is_atom(value) -> Atom.to_string(value)
      value when is_integer(value) -> Integer.to_string(value)
      _ -> nil
    end
  end

  defp map_value(map, keys) do
    case value(map, keys) do
      value when is_map(value) -> value
      _ -> nil
    end
  end

  defp list_value(map, keys) do
    case value(map, keys) do
      value when is_list(value) -> value
      _ -> []
    end
  end

  defp boolean_value(map, keys, default) do
    case value(map, keys) do
      nil -> default
      value when is_boolean(value) -> value
      "true" -> true
      "false" -> false
      _ -> default
    end
  end

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, _key, ""), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  defp blank?(value) when is_binary(value), do: String.trim(value) == ""
  defp blank?(nil), do: true
  defp blank?(_value), do: false

  defp infer_axis_camera_descriptors(details) do
    if axis_details?(details) do
      case build_axis_descriptor(details) do
        nil -> []
        descriptor -> [descriptor]
      end
    else
      []
    end
  end

  defp axis_details?(details) do
    metadata = map_value(details, ["metadata"]) || %{}
    enrichment = map_value(details, ["device_enrichment", "enrichment"]) || %{}
    camera = map_value(enrichment, ["camera"]) || %{}

    plugin_id = string_value(metadata, ["plugin"])
    vendor = string_value(camera, ["vendor"])

    cond do
      plugin_id == "axis-camera" -> true
      String.upcase(vendor || "") == "AXIS" -> true
      true -> false
    end
  end

  defp build_axis_descriptor(details) do
    host = string_value(details, ["camera_host"])
    device_info = map_value(details, ["device_info"]) || %{}
    streams = list_value(details, ["streams"])
    {serial, macs} = axis_device_info_identity(device_info)
    endpoint = first_present([string_value(details, ["camera_endpoint"]), host])
    camera_id = axis_camera_id(serial, macs, endpoint)

    if blank?(camera_id) do
      nil
    else
      %{
        "device_uid" => camera_id,
        "vendor" => "axis",
        "camera_id" => camera_id,
        "display_name" =>
          first_present([
            string_value(device_info, ["ProdFullName", "ProductFullName", "ProdNbr", "Brand"]),
            host
          ]),
        "source_origin" => first_stream_origin(streams),
        "stream_profiles" => Enum.map(streams, &axis_profile_descriptor/1),
        "identity" =>
          %{"serial" => serial} |> Enum.reject(fn {_key, value} -> blank?(value) end) |> Map.new()
      }
    end
  end

  defp axis_device_info_identity(device_info) do
    serial =
      ["S.Nbr", "SerialNumber", "Serial"]
      |> Enum.map(&string_value(device_info, [&1]))
      |> first_present()

    macs =
      Enum.map(
        [
          "MACAddress",
          "root.Network.eth0.MACAddress",
          "Network.HWaddress",
          "root.Network.HWaddress"
        ],
        &string_value(device_info, [&1])
      )

    {serial, macs}
  end

  defp axis_camera_id(serial, raw_macs, host) do
    mac = raw_macs |> List.wrap() |> Enum.find_value(&normalize_mac/1)
    first_present([serial, mac, axis_endpoint_id(host)])
  end

  defp axis_endpoint_id(host) when is_binary(host) do
    trimmed = String.trim(host)

    {ip, port} =
      case Regex.run(~r/^\[([^\]]+)\](?::(\d+))?$/, trimmed) do
        [_, bracketed, port] -> {bracketed, port}
        [_, bracketed] -> {bracketed, nil}
        _ -> split_ipv4_port(trimmed)
      end

    case :inet.parse_strict_address(String.to_charlist(ip)) do
      {:ok, _address} -> join_host_port(ip, port)
      _ -> nil
    end
  end

  defp axis_endpoint_id(_host), do: nil

  defp split_ipv4_port(value) do
    case Regex.run(~r/^([^:]+):(\d+)$/, value) do
      [_, ip, port] -> {ip, port}
      _ -> {value, nil}
    end
  end

  defp join_host_port(ip, port) when port in [nil, ""], do: ip

  defp join_host_port(ip, port) do
    if String.contains?(ip, ":"), do: "[#{ip}]:#{port}", else: "#{ip}:#{port}"
  end

  defp axis_profile_descriptor(stream) when is_map(stream) do
    url = string_value(stream, ["url"])

    %{
      "profile_name" => first_present([string_value(stream, ["id"]), "default"]),
      "vendor_profile_id" => string_value(stream, ["id"]),
      "source_origin" => reported_origin(stream, ["url"]),
      "rtsp_transport" => "tcp",
      "codec_hint" => codec_from_rtsp_url(url)
    }
  end

  defp axis_profile_descriptor(_stream), do: %{}

  defp extract_enrichment_camera_descriptors(details) when is_map(details) do
    enrichment = map_value(details, ["device_enrichment", "enrichment"]) || %{}

    case build_enrichment_descriptor(details, enrichment) do
      nil -> []
      descriptor -> [descriptor]
    end
  end

  defp build_enrichment_descriptor(details, enrichment)
       when is_map(details) and is_map(enrichment) do
    identity = map_value(enrichment, ["identity"]) || %{}
    camera = map_value(enrichment, ["camera"]) || %{}
    source = map_value(enrichment, ["source"]) || %{}
    streams = list_value(enrichment, ["streams"])

    vendor =
      camera
      |> string_value(["vendor"])
      |> case do
        nil -> nil
        value -> String.downcase(value)
      end

    camera_host =
      first_present([
        string_value(source, ["camera_host", "cameraHost"]),
        string_value(details, ["camera_host", "cameraHost"])
      ])

    vendor_camera_id =
      if vendor == "axis" do
        axis_camera_id(
          string_value(identity, ["serial"]),
          string_value(identity, ["mac"]),
          first_present([string_value(details, ["camera_endpoint"]), camera_host])
        )
      else
        first_present([
          string_value(camera, ["camera_id", "cameraId", "id"]),
          string_value(source, ["camera_id", "cameraId"]),
          string_value(identity, ["serial"]),
          string_value(identity, ["mac"]),
          camera_host
        ])
      end

    explicit_device_uid =
      first_present([
        string_value(enrichment, [
          "device_uid",
          "deviceUid",
          "canonical_device_id",
          "canonicalDeviceId"
        ]),
        string_value(source, [
          "device_uid",
          "deviceUid",
          "canonical_device_id",
          "canonicalDeviceId"
        ]),
        string_value(identity, [
          "device_uid",
          "deviceUid",
          "canonical_device_id",
          "canonicalDeviceId"
        ])
      ])

    if blank?(vendor) or blank?(vendor_camera_id) do
      nil
    else
      %{
        "device_uid" => explicit_device_uid,
        "vendor" => vendor,
        "camera_id" => vendor_camera_id,
        "display_name" =>
          first_present([
            string_value(camera, ["display_name", "displayName", "name", "model"]),
            string_value(source, ["camera_host", "cameraHost"]),
            string_value(details, ["camera_host", "cameraHost"])
          ]),
        "source_origin" => first_stream_origin(streams),
        "stream_profiles" => Enum.map(streams, &generic_profile_descriptor/1),
        "identity" => identity,
        "camera" => camera,
        "source" => source,
        "metadata" =>
          %{
            "camera_host" =>
              first_present([
                string_value(source, ["camera_host", "cameraHost"]),
                string_value(details, ["camera_host", "cameraHost"])
              ]),
            "plugin_id" => string_value(source, ["plugin_id", "pluginId"]),
            "insecure_skip_verify" =>
              boolean_value(source, ["insecure_skip_verify", "insecureSkipVerify"], nil),
            "device_enrichment" => enrichment
          }
          |> Enum.reject(fn {_key, value} -> is_nil(value) end)
          |> Map.new()
      }
    end
  end

  defp build_enrichment_descriptor(_details, _enrichment), do: nil

  defp generic_profile_descriptor(stream) when is_map(stream) do
    url = string_value(stream, @stream_url_keys)
    origin = reported_origin(stream, @stream_url_keys)

    metadata =
      %{
        "auth_mode" => string_value(stream, ["auth_mode", "authMode"]),
        "credential_reference_id" =>
          string_value(stream, ["credential_reference_id", "credentialReferenceId"]),
        "source" => string_value(stream, ["source"]),
        "protocol" => string_value(stream, ["protocol"]),
        "insecure_skip_verify" =>
          boolean_value(stream, ["insecure_skip_verify", "insecureSkipVerify"], nil)
      }
      |> Enum.reject(fn {_key, value} -> blank?(value) end)
      |> Map.new()

    %{
      "profile_name" =>
        first_present([
          string_value(stream, ["profile_name", "profileName", "name", "id"]),
          "default"
        ]),
      "vendor_profile_id" =>
        string_value(stream, [
          "vendor_profile_id",
          "vendorProfileId",
          "profile_id",
          "profileId",
          "id"
        ]),
      "source_origin" => origin,
      "rtsp_transport" =>
        first_present([
          string_value(stream, ["rtsp_transport", "rtspTransport", "transport"]),
          if is_binary(origin) and String.starts_with?(String.downcase(origin), "rtsp") do
            "tcp"
          end
        ]),
      "codec_hint" =>
        first_present([
          string_value(stream, ["codec_hint", "codecHint", "codec"]),
          codec_from_rtsp_url(url)
        ]),
      "metadata" => normalize_profile_metadata(metadata)
    }
  end

  defp generic_profile_descriptor(_stream), do: %{}

  defp resolve_descriptor_device_uid(descriptor, status, actor, resolve_device_uid)
       when is_map(descriptor) and is_function(resolve_device_uid, 3) do
    explicit_uid = descriptor_device_uid(descriptor)

    case resolve_device_uid.(descriptor, status, actor) do
      {:error, _} = error ->
        error

      {:ok, value} when is_binary(value) and value != "" ->
        apply_resolved_camera_device_uid(descriptor, explicit_uid, value, actor)

      {:ok, nil} ->
        {:ok, descriptor}

      value when is_binary(value) and value != "" ->
        apply_resolved_camera_device_uid(descriptor, explicit_uid, value, actor)

      _ ->
        {:ok, descriptor}
    end
  end

  defp apply_resolved_camera_device_uid(descriptor, explicit_uid, value, actor) do
    cond do
      blank?(explicit_uid) ->
        {:ok, Map.put(descriptor, "device_uid", value)}

      value == explicit_uid and not reusable_camera_device_uid?(explicit_uid, actor) ->
        case fallback_camera_device_uid_from_identity(descriptor, actor) do
          {:ok, fallback_uid} ->
            {:ok, Map.put(descriptor, "device_uid", fallback_uid)}

          {:error, _} = error ->
            error
        end

      value == explicit_uid ->
        {:ok, descriptor}

      IdentityReconciler.serviceradar_uuid?(value) and
          (replace_explicit_camera_uid?(explicit_uid, descriptor) or
             not reusable_camera_device_uid?(explicit_uid, actor)) ->
        {:ok, Map.put(descriptor, "device_uid", value)}

      true ->
        {:ok, descriptor}
    end
  end

  defp descriptor_device_uid(descriptor) when is_map(descriptor) do
    string_value(descriptor, [
      "device_uid",
      "deviceUid",
      "device_id",
      "deviceId",
      "canonical_device_id",
      "canonicalDeviceId",
      "uid"
    ])
  end

  defp replace_explicit_camera_uid?(explicit_uid, descriptor) do
    not blank?(explicit_uid) and
      (mac_like?(explicit_uid) or
         (blank?(descriptor_serial(descriptor)) and
            same_present_value?(
              normalize_identifier_component(explicit_uid),
              normalize_identifier_component(descriptor_vendor_camera_id(descriptor))
            )))
  end

  defp fallback_camera_device_uid_from_identity(descriptor, actor) when is_map(descriptor) do
    with {:ok, update} <- identity_update_from_descriptor(descriptor) do
      ids = IdentityReconciler.extract_strong_identifiers(update)

      case resolve_camera_identity(ids, update, actor) do
        {:ok, uid} when is_binary(uid) and uid != "" ->
          if reusable_camera_device_uid?(uid, actor) do
            {:ok, uid}
          else
            fallback_generated_camera_uid(ids, update, actor)
          end

        {:ok, nil} ->
          fallback_generated_camera_uid(ids, update, actor)

        {:error, _} = error ->
          error

        _ ->
          fallback_generated_camera_uid(ids, update, actor)
      end
    end
  end

  defp fallback_camera_device_uid_from_identity(_descriptor, _actor), do: {:error, :unresolved}

  defp fallback_generated_camera_uid(ids, update, actor) when is_map(ids) do
    if IdentityReconciler.has_strong_identifier?(ids) do
      {:ok, IdentityReconciler.generate_deterministic_device_id(ids)}
    else
      IdentityReconciler.resolve_device_id(update, actor: actor)
    end
  end

  defp reusable_camera_device_uid?(uid, actor) when is_binary(uid) and uid != "" do
    DeviceClaimPolicy.reusable_for_claim?(uid, :camera, actor)
  end

  defp reusable_camera_device_uid?(_uid, _actor), do: true

  defp default_resolve_device_uid(descriptor, status, actor) do
    case resolve_identity_from_hints(descriptor, status, actor) do
      {:ok, uid} when is_binary(uid) and uid != "" -> {:ok, uid}
      {:error, reason} when reason in [:not_found, :no_identity_hints, :unresolved] -> {:ok, nil}
      {:error, _} = error -> error
      _ -> {:ok, nil}
    end
  end

  defp resolve_identity_from_hints(descriptor, _status, actor) when is_map(descriptor) do
    case lookup_device_uid_from_existing_source(descriptor, actor) do
      {:ok, uid} ->
        {:ok, uid}

      {:error, {:source_lookup_failed, _}} = error ->
        error

      _ ->
        with {:ok, update} <- identity_update_from_descriptor(descriptor) do
          ids = IdentityReconciler.extract_strong_identifiers(update)

          case resolve_camera_identity(ids, update, actor) do
            {:ok, uid} when is_binary(uid) and uid != "" -> {:ok, uid}
            {:ok, nil} -> {:error, :not_found}
            {:error, _} = error -> error
            _ -> {:error, :not_found}
          end
        end
    end
  end

  defp resolve_identity_from_hints(_descriptor, _status, _actor), do: {:error, :unresolved}

  defp resolve_camera_identity(ids, update, actor) when is_map(update) do
    if IdentityReconciler.has_strong_identifier?(ids) do
      resolve_strong_camera_identity(ids, actor)
    else
      IdentityReconciler.resolve_device_id(update, actor: actor)
    end
  end

  defp lookup_device_uid_from_existing_source(descriptor, actor) when is_map(descriptor) do
    vendor = string_value(descriptor, ["vendor"])
    vendor_camera_id = descriptor_vendor_camera_id(descriptor)

    if blank?(vendor) or blank?(vendor_camera_id) do
      {:error, :not_found}
    else
      Source
      |> Ash.Query.for_read(:read)
      |> Ash.Query.filter(vendor == ^vendor and vendor_camera_id == ^vendor_camera_id)
      |> Ash.Query.limit(1)
      |> Ash.read(actor: actor)
      |> Page.unwrap()
      |> case do
        {:ok, [%Source{device_uid: device_uid} | _]}
        when is_binary(device_uid) and device_uid != "" ->
          if camera_source_device_uid_reusable?(device_uid, actor) do
            {:ok, device_uid}
          else
            {:error, :agent_managed_source_device}
          end

        {:ok, []} ->
          {:error, :not_found}

        {:error, reason} ->
          {:error, {:source_lookup_failed, reason}}

        _ ->
          {:error, :not_found}
      end
    end
  end

  defp camera_source_device_uid_reusable?(device_uid, actor) do
    reusable_camera_device_uid?(device_uid, actor)
  end

  defp resolve_strong_camera_identity(ids, actor) when is_map(ids) do
    case IdentityReconciler.lookup_by_strong_identifiers(ids, actor) do
      {:ok, uid} when is_binary(uid) and uid != "" ->
        {:ok, uid}

      {:ok, nil} ->
        {:ok, IdentityReconciler.generate_deterministic_device_id(ids)}

      {:error, _} = error ->
        error

      _ ->
        {:ok, IdentityReconciler.generate_deterministic_device_id(ids)}
    end
  end

  defp identity_update_from_descriptor(descriptor) do
    mac = descriptor_mac(descriptor)
    ip = descriptor_ip(descriptor)
    integration_id = descriptor_integration_id(descriptor)

    if blank?(mac) and blank?(ip) and blank?(integration_id) do
      {:error, :no_identity_hints}
    else
      {:ok,
       %{
         device_id: nil,
         ip: ip,
         mac: mac,
         partition: "default",
         metadata:
           %{}
           |> maybe_put("integration_id", integration_id)
           |> maybe_put(
             "integration_type",
             if blank?(integration_id) do
               nil
             else
               "camera_plugin"
             end
           )
       }}
    end
  end

  defp descriptor_hostname(descriptor) when is_map(descriptor) do
    metadata = map_value(descriptor, ["metadata"]) || %{}
    source = map_value(descriptor, ["source"]) || %{}

    first_present([
      string_value(source, ["camera_host", "cameraHost", "hostname", "host"]),
      string_value(metadata, ["camera_host", "cameraHost", "hostname", "host"])
    ])
  end

  defp descriptor_mac(descriptor) when is_map(descriptor) do
    descriptor
    |> map_value(["identity"])
    |> case do
      nil ->
        descriptor_mac_fallback(descriptor)

      identity ->
        first_present([
          string_value(identity, ["mac"]),
          descriptor_mac_fallback(descriptor)
        ])
    end
  end

  defp descriptor_mac_fallback(descriptor) when is_map(descriptor) do
    case descriptor_device_uid(descriptor) do
      value when is_binary(value) and value != "" ->
        if mac_like?(value) do
          value
        end

      _ ->
        nil
    end
  end

  defp descriptor_ip(descriptor) when is_map(descriptor) do
    candidate =
      first_present([
        string_value(descriptor, ["ip", "ip_address", "ipAddress"]),
        descriptor_hostname(descriptor)
      ])

    if ip_address?(candidate) do
      candidate
    end
  end

  defp descriptor_integration_id(descriptor) when is_map(descriptor) do
    vendor = string_value(descriptor, ["vendor"])
    serial = descriptor_serial(descriptor)

    cond do
      not blank?(descriptor_identity_integration_id(descriptor)) ->
        descriptor_identity_integration_id(descriptor)

      not blank?(serial) and not blank?(vendor) ->
        "#{vendor}:serial:#{serial}"

      not blank?(descriptor_vendor_camera_id(descriptor)) and not blank?(vendor) ->
        "#{vendor}:camera:#{descriptor_vendor_camera_id(descriptor)}"

      true ->
        nil
    end
  end

  defp descriptor_serial(descriptor) when is_map(descriptor) do
    descriptor
    |> map_value(["identity"])
    |> case do
      identity when is_map(identity) -> string_value(identity, ["serial"])
      _ -> nil
    end
  end

  defp descriptor_identity_integration_id(descriptor) when is_map(descriptor) do
    descriptor
    |> map_value(["identity"])
    |> case do
      identity when is_map(identity) ->
        string_value(identity, ["integration_id", "integrationId"])

      _ ->
        nil
    end
  end

  defp normalize_profile_metadata(metadata) when is_map(metadata) do
    auth_mode =
      metadata
      |> string_value(["auth_mode", "authMode"])
      |> normalize_auth_mode()

    credential_reference_id =
      metadata
      |> string_value(["credential_reference_id", "credentialReferenceId"])
      |> case do
        value when auth_mode in ["basic", "digest", "unknown"] -> value
        _ -> nil
      end

    metadata
    |> maybe_put("auth_mode", auth_mode)
    |> maybe_put("credential_reference_id", credential_reference_id)
    |> allowed_profile_metadata()
  end

  defp normalize_profile_metadata(_metadata), do: %{}

  defp normalize_auth_mode(value) when is_binary(value) do
    case String.downcase(String.trim(value)) do
      "none" -> "none"
      "basic" -> "basic"
      "digest" -> "digest"
      "unknown" -> "unknown"
      _ -> "unknown"
    end
  end

  defp normalize_auth_mode(_value), do: nil

  # Hostname agreement is not identity (stop-name-as-identity-evidence, D1 & D9).
  # After creating a camera device (and completing any address claim), record a
  # review decision only when the descriptor's own hostname matches exactly one
  # other live device in the same partition.
  defp maybe_record_hostname_review(%Device{} = written, descriptor_hostname, ip, actor) do
    case normalize_hostname(descriptor_hostname) do
      nil ->
        :ok

      normalized ->
        case unique_same_hostname_device_uid(written, normalized, actor) do
          {:ok, matched_uid} ->
            DecisionLog.record(
              :policy_block,
              "hostname_agreement_not_identity",
              [written.uid, matched_uid],
              subject: ip,
              source: "camera_hostname",
              evidence: %{
                "name" => String.trim(descriptor_hostname),
                "ip" => ip,
                "incoming_device_uid" => written.uid,
                "existing_device_uid" => matched_uid
              }
            )

          :none ->
            :ok

          :ambiguous ->
            :ok

          {:error, reason} ->
            Logger.warning(
              "Failed to check same-hostname devices for camera #{written.uid}: #{inspect(reason)}"
            )

            :ok
        end
    end
  end

  defp normalize_hostname(hostname) when is_binary(hostname) do
    case String.trim(hostname) do
      "" -> nil
      trimmed -> String.downcase(trimmed)
    end
  end

  defp normalize_hostname(_hostname), do: nil

  defp unique_same_hostname_device_uid(%Device{} = written, normalized_hostname, actor) do
    partition = written.partition
    device_uid = written.uid

    Device
    |> Ash.Query.for_read(:read, %{include_deleted: false}, actor: actor)
    |> Ash.Query.filter(
      is_nil(deleted_at) and
        partition == ^partition and
        uid != ^device_uid and
        fragment("lower(btrim(?)) = ?", hostname, ^normalized_hostname)
    )
    |> Ash.Query.select([:uid])
    |> Ash.Query.limit(2)
    |> Ash.read(actor: actor)
    |> Page.unwrap()
    |> case do
      {:ok, [%Device{uid: matched_uid}]} when is_binary(matched_uid) and matched_uid != "" ->
        {:ok, matched_uid}

      {:ok, []} ->
        :none

      {:ok, [_first, _second | _]} ->
        :ambiguous

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp ash_not_found?(%Ash.Error.Query.NotFound{}), do: true

  defp ash_not_found?(%Ash.Error.Invalid{errors: errors}) when is_list(errors) do
    Enum.any?(errors, &ash_not_found?/1)
  end

  defp ash_not_found?(_reason), do: false

  defp ip_address?(value) when is_binary(value) do
    case :inet.parse_address(String.to_charlist(String.trim(value))) do
      {:ok, _address} -> true
      _ -> false
    end
  end

  defp ip_address?(_value), do: false

  defp mac_like?(value) when is_binary(value) do
    trimmed = String.trim(value)
    normalized = trimmed |> String.replace(":", "") |> String.replace("-", "")

    match?({:error, _}, :inet.parse_strict_address(String.to_charlist(trimmed))) and
      byte_size(normalized) == 12 and String.match?(normalized, ~r/\A[0-9A-Fa-f]{12}\z/)
  end

  defp first_stream_origin(streams),
    do: Enum.find_value(streams, &(is_map(&1) and reported_origin(&1, @stream_url_keys)))

  defp codec_from_rtsp_url(nil), do: nil

  defp codec_from_rtsp_url(url) when is_binary(url) do
    case URI.parse(url) do
      %URI{query: nil} ->
        nil

      %URI{query: query} ->
        query
        |> URI.decode_query()
        |> Map.get("videocodec")
    end
  end

  defp first_present(values) do
    Enum.find_value(values, fn value ->
      if blank?(value) do
        nil
      else
        value
      end
    end)
  end
end
