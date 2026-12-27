defmodule ServiceRadar.Inventory.DeviceDiscoveryIngestor do
  @moduledoc """
  Ingests plugin-emitted device discovery/enrichment records into inventory.

  Plugins emit `serviceradar.device_discovery.v1` envelopes inside the normal
  `serviceradar.plugin_result.v1` payload. This module translates those records
  into the existing SyncIngestor update contract so discovered devices reconcile
  into `platform.ocsf_devices` and device identifiers.

  ## Integration id format

  A nonblank plugin `integration_id` takes precedence. Otherwise, when a
  suitable key exists, the derived id has the form

      <source>:<kind>:<key>

  where `<source>` is the discovery envelope source (fallback `"plugin"`),
  `<kind>` is the device type/kind/role (fallback `"device"`), and `<key>` is
  the most stable available identity component, preferred in this order:

  1. serial number (`serial`/`serial_number`/`serialNumber`)
  2. stable hardware id (`hardware_id`, `hw_id`, `machine_id`, `chassis_id`,
     `chassis_serial`, `asset_tag`, `uuid`, `hardware_uuid` and camelCase
     variants)
  3. first universally administered unicast MAC from the primary field,
     then `metadata.mac_addresses`, then `alt_mac:` metadata keys.
     `Mac.normalize_mac_list/1` normalizes each address to 12 uppercase hex
     digits so separator and case differences cannot rotate the id.

  Hostnames/names/hosts are never used as the id component: many hosts share a
  name, and a name-keyed id would merge unrelated devices. Locally administered
  (randomized) and multicast MACs never key a derived `integration_id` either.
  When none of those keys exist, no `integration_id` is derived and the record
  resolves by its remaining evidence. A source whose MACs rotate needs a
  plugin-supplied stable id; without one, a MAC change may produce a new record.

  An update is admitted only on evidence the identity resolver can use: a
  `sr:`/`serviceradar:` device id, a valid integration id, an Armis/NetBox id,
  an agent id from a source that reports on itself (an observer agent's id
  names the scanner, not the device), hardware serial or TLS fingerprint, a
  valid MAC of any kind, or a valid IP address. A plugin-local `device_id`
  alone is insufficient.
  Any other update is skipped and counted as `:no_identity_evidence` in the
  settled ingest outcome. An update whose only evidence is a locally
  administered MAC is still written with no derived `integration_id`.

  A complete source snapshot is always checked for freshness and validated
  against every admitted record. A record admitted without an integration id
  passes that validation, but the snapshot is then not activated: it advances
  source absence only when no record was skipped and every admitted record
  carries an integration id, so reported records are never marked absent.
  """

  @behaviour ServiceRadar.Observability.PluginResultHandler

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Automation.Ansible.AwxInventoryObservationFence
  alias ServiceRadar.Automation.Ansible.AwxMembershipReconciler
  alias ServiceRadar.Inventory.Availability.Sources
  alias ServiceRadar.Inventory.Availability.SyncEvidence
  alias ServiceRadar.Inventory.Device
  alias ServiceRadar.Inventory.DeviceClaimPolicy
  alias ServiceRadar.Inventory.DeviceSourceObservationIngestor
  alias ServiceRadar.Inventory.HypervisorEnrichmentIngestor
  alias ServiceRadar.Inventory.Identity.Address
  alias ServiceRadar.Inventory.Identity.AwxSourceRetirementWorker
  alias ServiceRadar.Inventory.Identity.GuestAddress
  alias ServiceRadar.Inventory.Identity.Ids
  alias ServiceRadar.Inventory.Identity.Mac
  alias ServiceRadar.Inventory.Identity.MergeEngine
  alias ServiceRadar.Inventory.Identity.SourceAuthorityGuard
  alias ServiceRadar.Inventory.IdentityReconciler
  alias ServiceRadar.Inventory.Sync.Normalize
  alias ServiceRadar.Inventory.Sync.SourcePolicy
  alias ServiceRadar.Inventory.SyncIngestor
  alias ServiceRadar.Observability.PluginResultHandlerOutcome
  alias ServiceRadar.Observability.PluginResultProvenance
  alias ServiceRadar.Repo

  require Logger

  @schema "serviceradar.device_discovery.v1"

  @settled_reasons [
    :stale_awx_membership_generation,
    :awx_inventory_observation_bootstrap_requires_newer_generation,
    :stale_source_snapshot,
    :no_identity_evidence
  ]

  @refused_reasons [
    :mixed_superseded_awx_observation,
    :awx_inventory_observation_conflict,
    :awx_existing_membership_ceiling_exceeded,
    :too_many_awx_aggregates,
    :too_many_hosts,
    :too_many_awx_device_evidence_rows,
    :invalid_awx_membership_aggregate,
    :invalid_devices,
    :controller_mismatch,
    :missing_awx_host_metadata,
    :invalid_awx_host,
    :host_generation_mismatch,
    :host_fingerprint_mismatch,
    :duplicate_awx_controller_aggregate,
    :duplicate_awx_host_source_tuple,
    :invalid_controller_id,
    :invalid_positive_integer,
    :invalid_source_generation,
    :invalid_source_fingerprint,
    :invalid_boolean,
    :invalid_observed_at,
    :missing_required_string,
    :incomplete_source_snapshot,
    :invalid_inventory_source,
    :invalid_source_instance,
    :invalid_collection_id,
    :invalid_content_hash,
    :invalid_query_hash,
    :invalid_snapshot_timestamp,
    :source_snapshot_device_limit_exceeded,
    :duplicate_source_object,
    :invalid_source_object_id,
    :invalid_source_integration_id,
    :source_metadata_too_large,
    :invalid_resolved_source_snapshot,
    :invalid_resolved_source_observation,
    :collection_content_mismatch,
    :unresolved_source_identifiers
  ]

  @impl true
  def settled_reasons, do: @settled_reasons

  @impl true
  def refused_reasons, do: @refused_reasons

  @impl true
  @spec supports?(map() | list(), map()) :: boolean()
  def supports?(payload, status \\ %{})

  def supports?(payload, status) when is_list(payload) do
    Enum.any?(payload, &supports?(&1, status))
  end

  def supports?(payload, _status) when is_map(payload) do
    payload
    |> discovery_envelopes()
    |> Enum.any?()
  end

  def supports?(_payload, _status), do: false

  @impl true
  @spec ingest(map() | list(), map(), keyword()) :: PluginResultHandlerOutcome.t()
  def ingest(payload, status, opts \\ [])

  def ingest(payload, status, opts) when is_list(payload) do
    payload
    |> Enum.find(&is_map/1)
    |> case do
      nil -> :ok
      entry -> ingest(entry, status, opts)
    end
  end

  def ingest(payload, status, opts) when is_map(payload) do
    result =
      case AwxMembershipReconciler.parse(payload) do
        {:ok, aggregates} ->
          ingest_with_membership_ordering(aggregates, payload, status, opts)

        {:error, reason} ->
          {:error, reason}
      end

    case result do
      :ok -> :ok
      {:settled, _reason, _meta} = settled -> settled
      {:refused, _reason, _meta} = refused -> refused
      {:error, reason} -> classify_discovery_error(reason, status)
    end
  rescue
    e ->
      Logger.warning("Plugin device discovery ingest failed: #{Exception.message(e)}")
      {:error, e}
  end

  def ingest(_payload, _status, _opts), do: :ok

  defp ingest_with_membership_ordering([], payload, status, opts),
    do: ingest_payload(payload, status, opts, false)

  defp ingest_with_membership_ordering(aggregates, payload, status, opts) do
    transaction =
      Keyword.get(opts, :membership_transaction, &AwxInventoryObservationFence.with_locks/2)

    emit_state_events =
      Keyword.get(opts, :emit_state_events, &SyncIngestor.emit_committed_state_events/1)

    retire_absent = Keyword.get(opts, :retire_absent, &AwxSourceRetirementWorker.enqueue/1)

    case transaction.(aggregates, fn -> ingest_payload(payload, status, opts, true) end) do
      {:ok, %{notifications: notifications, state_events: state_events} = committed} ->
        :ok = emit_state_events.(state_events)
        queue_awx_source_retirement(aggregates, retire_absent)

        case AwxMembershipReconciler.notify_committed(notifications, opts) do
          :ok ->
            finalize_no_identity_evidence(Map.get(committed, :no_identity_evidence, 0), status)

          other ->
            other
        end

      {:ok, {:superseded, superseded}} ->
        settle_superseded(superseded, payload, status)

      other ->
        other
    end
  end

  # A newer observation of the controller is already recorded and its generation only
  # advances, so this one can never be applied: redelivering it fails the same way every
  # time. When every discovery envelope in the payload is covered by the fence, return
  # `{:settled, :stale_awx_membership_generation, metadata}`. When the payload mixes a
  # superseded AWX aggregate with an un-ruled generic `device_discovery` envelope, refuse
  # on first delivery so the un-ruled envelope is never acknowledged unapplied.
  defp settle_superseded([first | _] = superseded, payload, status) do
    meta = superseded_metadata(first, status)

    if length(discovery_envelopes(payload)) == length(superseded) do
      {:settled, :stale_awx_membership_generation, meta}
    else
      {:refused, :mixed_superseded_awx_observation, meta}
    end
  end

  defp superseded_metadata(
         {:stale_awx_membership_generation, controller_id, generation, current},
         status
       ) do
    status
    |> base_discovery_meta()
    |> Map.merge(%{
      controller_id: controller_id,
      source_generation: generation,
      recorded_generation: current
    })
  end

  defp superseded_metadata(_other, status), do: base_discovery_meta(status)

  defp classify_discovery_error(
         :awx_inventory_observation_bootstrap_requires_newer_generation,
         status
       ) do
    {:settled, :awx_inventory_observation_bootstrap_requires_newer_generation,
     base_discovery_meta(status)}
  end

  defp classify_discovery_error(:stale_source_snapshot, status) do
    {:settled, :stale_source_snapshot, base_discovery_meta(status)}
  end

  defp classify_discovery_error(
         {:stale_awx_membership_generation, controller_id, generation, current},
         status
       ) do
    {:refused, :mixed_superseded_awx_observation,
     Map.merge(base_discovery_meta(status), %{
       controller_id: controller_id,
       source_generation: generation,
       recorded_generation: current
     })}
  end

  defp classify_discovery_error(:awx_inventory_observation_conflict, status) do
    {:refused, :awx_inventory_observation_conflict, base_discovery_meta(status)}
  end

  defp classify_discovery_error(
         {:conflicting_awx_inventory_observation, controller_id, generation},
         status
       ) do
    {:refused, :awx_inventory_observation_conflict,
     Map.merge(base_discovery_meta(status), %{
       controller_id: controller_id,
       source_generation: generation
     })}
  end

  defp classify_discovery_error(
         {:conflicting_awx_membership_fingerprint, controller_id, generation},
         status
       ) do
    {:refused, :awx_inventory_observation_conflict,
     Map.merge(base_discovery_meta(status), %{
       controller_id: controller_id,
       source_generation: generation
     })}
  end

  defp classify_discovery_error(
         {:conflicting_same_generation_awx_membership_state, _membership_tuple},
         status
       ) do
    {:refused, :awx_inventory_observation_conflict, base_discovery_meta(status)}
  end

  defp classify_discovery_error({:too_many_existing_awx_memberships, count, max}, status) do
    {:refused, :awx_existing_membership_ceiling_exceeded,
     Map.merge(base_discovery_meta(status), %{count: count, max: max})}
  end

  defp classify_discovery_error({:too_many_awx_aggregates, count, max}, status) do
    {:refused, :too_many_awx_aggregates,
     Map.merge(base_discovery_meta(status), %{count: count, max: max})}
  end

  defp classify_discovery_error({:too_many_hosts, count, max}, status) do
    {:refused, :too_many_hosts, Map.merge(base_discovery_meta(status), %{count: count, max: max})}
  end

  defp classify_discovery_error({:too_many_awx_device_evidence_rows, max}, status) do
    {:refused, :too_many_awx_device_evidence_rows,
     Map.put(base_discovery_meta(status), :max, max)}
  end

  defp classify_discovery_error({:invalid_awx_membership_aggregate, inner}, status) do
    {:refused, :invalid_awx_membership_aggregate,
     Map.put(base_discovery_meta(status), :detail, inspect(inner))}
  end

  defp classify_discovery_error({:controller_mismatch, reported, expected}, status) do
    {:refused, :controller_mismatch,
     Map.merge(base_discovery_meta(status), %{
       controller_id: expected,
       reported_controller_id: reported
     })}
  end

  defp classify_discovery_error({:unresolved_source_identifiers, unresolved}, status) do
    {:refused, :unresolved_source_identifiers,
     Map.put(base_discovery_meta(status), :unresolved_count, length(List.wrap(unresolved)))}
  end

  defp classify_discovery_error(:unresolved_source_identifier, status) do
    {:refused, :unresolved_source_identifiers, base_discovery_meta(status)}
  end

  defp classify_discovery_error(reason, status) when reason in @refused_reasons do
    {:refused, reason, base_discovery_meta(status)}
  end

  defp classify_discovery_error(reason, _status), do: {:error, reason}

  defp base_discovery_meta(status) do
    %{
      agent_id: status_field(status, :agent_id),
      assignment_id: status_field(status, :assignment_id),
      partition: optional_partition(status)
    }
  end

  defp optional_partition(status) when is_map(status) do
    case Map.get(status, :partition) || Map.get(status, "partition") do
      value when is_binary(value) -> blank_to_nil(String.trim(value))
      _ -> nil
    end
  end

  defp optional_partition(_status), do: nil

  # Only a complete observation proves a host absent, so only one queues the controller's
  # retirement pass, after it commits (`AwxSourceRetirementWorker`).
  defp queue_awx_source_retirement(aggregates, retire_absent) do
    for %{complete: true, controller_id: controller_id} <- aggregates,
        do: :ok = retire_absent.(controller_id)

    :ok
  end

  defp ingest_payload(payload, status, opts, serialize_awx?) do
    actor =
      Keyword.get_lazy(opts, :actor, fn -> SystemActor.system(:device_discovery_ingestor) end)

    device_sync = Keyword.get(opts, :device_sync, &sync_device_inventory/2)
    membership_sync = Keyword.get(opts, :membership_sync, &sync_awx_memberships/2)

    membership_preflight =
      Keyword.get(opts, :membership_preflight, &preflight_awx_memberships/2)

    source_observation_sync =
      Keyword.get(opts, :source_observation_sync, &sync_source_observations/3)

    source_observation_preflight =
      Keyword.get(opts, :source_observation_preflight, &preflight_source_observations/3)

    {discovery_batches, skipped_count} =
      payload
      |> discovery_envelopes()
      |> Enum.map_reduce(0, fn envelope, skipped ->
        {updates, envelope_skipped} = device_updates(envelope, payload, status)
        {discovery_batch(envelope, updates, envelope_skipped), skipped + envelope_skipped}
      end)

    context = source_observation_context(status, actor)
    membership_context = %{actor: actor, return_notifications?: serialize_awx?}

    device_context = %{
      actor: actor,
      serialize_awx?: serialize_awx?,
      availability_evidence: availability_observation(status)
    }

    with :ok <- membership_preflight.(payload, %{actor: actor}),
         {:ok, process_batches} <-
           preflight_source_observation_batches(
             discovery_batches,
             context,
             source_observation_preflight
           ),
         updates = Enum.flat_map(process_batches, & &1.updates),
         {:ok, state_events} <- sync_devices_if_present(updates, device_context, device_sync),
         :ok <-
           sync_source_observation_batches(
             process_batches,
             context,
             source_observation_sync
           ) do
      case membership_sync.(payload, membership_context) do
        {:ok, notifications} when serialize_awx? and is_list(notifications) ->
          {:ok,
           %{
             notifications: notifications,
             state_events: state_events,
             no_identity_evidence: skipped_count
           }}

        :ok when serialize_awx? ->
          {:ok,
           %{
             notifications: [],
             state_events: state_events,
             no_identity_evidence: skipped_count
           }}

        :ok ->
          finalize_no_identity_evidence(skipped_count, status)

        result ->
          result
      end
    end
  end

  defp sync_device_inventory(updates, context) when is_list(updates) do
    updates = enrich_and_reconcile_awx_updates(updates, context.actor)
    opts = [actor: context.actor, availability_evidence: context.availability_evidence]

    opts =
      if context.serialize_awx?,
        do: Keyword.merge(opts, batch_concurrency: 1, defer_state_events?: true),
        else: opts

    SyncIngestor.ingest_updates(updates, opts)
  end

  # A discovery record's is_available is evidence registered under the reporting
  # plugin, whose approved manifest declares its authority class
  # (Availability.Sources). The plugin is the one the agent's status names; a record
  # without is_available, or a result that names no plugin, carries no evidence.
  @doc false
  def availability_observation(status) do
    case status_field(status, :plugin_id) do
      nil ->
        &SyncEvidence.default_observation/1

      plugin_id ->
        source_kind = Sources.plugin_kind(plugin_id)
        assignment_id = status_field(status, :assignment_id)
        agent_id = status_field(status, :agent_id)

        fn
          %{is_available: available?} = update when is_boolean(available?) ->
            %{
              source_kind: source_kind,
              source_instance: assignment_id,
              reporter_agent_id: agent_id,
              state: if(available?, do: :up, else: :down),
              observed_at: SyncEvidence.observed_at(update)
            }

          _update ->
            nil
        end
    end
  end

  defp status_field(status, key) when is_map(status) do
    labels = Map.get(status, :labels) || Map.get(status, "labels") || %{}

    Enum.find_value(
      [Map.get(status, key), Map.get(status, to_string(key)), label(labels, key)],
      fn
        value when is_binary(value) -> blank_to_nil(String.trim(value))
        _value -> nil
      end
    )
  end

  defp status_field(_status, _key), do: nil

  defp label(labels, key) when is_map(labels),
    do: Map.get(labels, key) || Map.get(labels, to_string(key))

  defp label(_labels, _key), do: nil

  defp sync_devices_if_present([], _context, _device_sync), do: {:ok, []}

  defp sync_devices_if_present(updates, context, device_sync) do
    case device_sync.(updates, context) do
      :ok -> {:ok, []}
      {:ok, effects} when context.serialize_awx? and is_list(effects) -> {:ok, effects}
      {:error, _reason} = error -> error
      other -> {:error, {:invalid_device_sync_result, other}}
    end
  end

  defp sync_source_observations(envelope, updates, context) do
    DeviceSourceObservationIngestor.ingest(envelope, updates, context)
  end

  defp preflight_source_observations(envelope, updates, context) do
    DeviceSourceObservationIngestor.preflight(envelope, updates, context,
      allow_missing_integration_id: true
    )
  end

  defp source_observation_context(status, actor) do
    %{
      actor: actor,
      partition: partition_value(status)
    }
  end

  defp preflight_source_observation_batches(batches, context, preflight) do
    batches
    |> Enum.reduce_while({:ok, []}, fn batch, acc ->
      case preflight.(batch.envelope, batch.updates, context) do
        :ok -> {:cont, keep_preflight_batch(acc, batch)}
        {:ok, :process} -> {:cont, keep_preflight_batch(acc, batch)}
        {:ok, :idempotent} -> {:cont, acc}
        {:error, _} = error -> defer_or_halt(acc, error)
        _other -> {:halt, {:error, :invalid_source_observation_preflight_result}}
      end
    end)
    |> case do
      {:ok, process_batches} -> {:ok, Enum.reverse(process_batches)}
      error -> error
    end
  end

  defp sync_source_observation_batches(batches, context, source_observation_sync) do
    batches
    |> Enum.filter(& &1.activate?)
    |> Enum.reduce_while(:ok, fn batch, acc ->
      case source_observation_sync.(batch.envelope, batch.updates, context) do
        :ok -> {:cont, acc}
        {:error, _} = error -> defer_or_halt(acc, error)
        _other -> {:halt, {:error, :invalid_source_observation_result}}
      end
    end)
  end

  defp keep_preflight_batch({:ok, batches}, batch), do: {:ok, [batch | batches]}
  defp keep_preflight_batch(deferred_error, _batch), do: deferred_error

  defp defer_or_halt(acc, {:error, reason} = error) do
    case {deferred_outcome(acc), classify_discovery_error(reason, nil)} do
      {_deferred, {:error, _reason}} -> {:halt, error}
      {:refused, _outcome} -> {:cont, acc}
      {:settled, {:settled, _reason, _meta}} -> {:cont, acc}
      {_deferred, _outcome} -> {:cont, error}
    end
  end

  defp deferred_outcome({:error, reason}), do: reason |> classify_discovery_error(nil) |> elem(0)

  defp deferred_outcome(_acc), do: nil

  defp sync_awx_memberships(payload, context) do
    AwxMembershipReconciler.reconcile(payload,
      actor: context.actor,
      return_notifications?: context.return_notifications?
    )
  end

  defp preflight_awx_memberships(payload, _context) do
    AwxMembershipReconciler.preflight(payload)
  end

  defp discovery_envelopes(payload) do
    direct =
      if discovery_envelope?(payload) do
        [payload]
      else
        []
      end

    nested =
      payload
      |> list_value(["device_discovery", "deviceDiscovery", "discoveries"])
      |> Enum.filter(&discovery_envelope?/1)

    direct ++ nested
  end

  defp discovery_envelope?(value) when is_map(value) do
    string_value(value, ["schema"]) == @schema
  end

  defp discovery_envelope?(_value), do: false

  defp device_updates(envelope, payload, status) do
    {updates_rev, skipped} =
      envelope
      |> list_value(["devices", "assets"])
      |> Enum.reduce({[], 0}, fn device, {updates, skipped} ->
        case device_update(device, envelope, payload, status) do
          {:ok, update} -> {[update | updates], skipped}
          {:skip, :no_identity_evidence} -> {updates, skipped + 1}
        end
      end)

    {Enum.reverse(updates_rev), skipped}
  end

  defp device_update(device, envelope, payload, status) do
    metadata = device_metadata(device, envelope, payload)

    mac =
      string_value(device, ["mac", "mac_address", "macAddress"]) ||
        first_metadata_mac(metadata)

    update = %{
      "device_id" => string_value(device, ["device_id", "deviceId", "uid"]),
      "ip" => device_ip(device),
      "mac" => mac,
      "hostname" => string_value(device, ["hostname", "name", "host"]),
      "partition" => partition_value(status),
      "source" =>
        string_value(envelope, ["source"]) ||
          string_value(payload, ["source"]) ||
          "plugin_device_discovery",
      "is_available" => bool_value(device, ["is_available", "isAvailable"]),
      "is_managed" => managed_value(device, metadata),
      "os" => map_value(device, ["os"]) || map_value(metadata, ["os"]),
      "hw_info" => map_value(device, ["hw_info"]) || map_value(metadata, ["hw_info"]),
      "owner" => map_value(device, ["owner"]) || map_value(metadata, ["owner"]),
      "metadata" => metadata,
      "tags" => device_tags(device),
      "source_instance" =>
        string_value(map_value(envelope, ["metadata"]) || %{}, ["source_instance"]) ||
          string_value(envelope, ["source_instance"]),
      "plugin_assignment_id" => provenance_assignment_id(status),
      "facts" => discovery_facts(device, metadata)
    }

    if strong_enough?(update) do
      {:ok, update}
    else
      {:skip, :no_identity_evidence}
    end
  end

  defp provenance_assignment_id(status) do
    with %{"assignment_id" => assignment_id} <- PluginResultProvenance.from_status(status),
         {:ok, uuid} <- Ecto.UUID.cast(assignment_id) do
      uuid
    else
      _ -> nil
    end
  end

  defp first_metadata_mac(metadata), do: metadata |> device_macs(nil) |> List.first()

  defp device_macs(metadata, primary),
    do: Ids.extract_mac_values(%{mac: primary}, metadata || %{})

  defp strong_enough?(update) do
    normalized = Normalize.normalize_update(update)
    ids = SourcePolicy.effective_identifiers(%{normalized | mac: nil})

    Ids.serviceradar_uuid?(normalized.device_id) or
      Ids.service_device_id?(normalized.device_id) or
      Ids.has_strong_identifier?(ids) or
      Ids.extract_mac_values(normalized, normalized.metadata) != [] or
      valid_ip?(ids.ip)
  end

  defp discovery_batch(envelope, updates, skipped) do
    %{
      envelope: envelope,
      updates: updates,
      activate?:
        skipped == 0 and Enum.all?(updates, &present?(get_in(&1, ["metadata", "integration_id"])))
    }
  end

  defp finalize_no_identity_evidence(0, _status), do: :ok

  defp finalize_no_identity_evidence(count, status) do
    {:settled, :no_identity_evidence,
     Map.put(base_discovery_meta(status), :no_identity_evidence, count)}
  end

  # Resolve the device's canonical IP. Most plugins set `ip` directly. The AWX
  # inventory-sync plugin extracts `ansible_host` from the host's variables and
  # stamps it on `metadata.awx.ansible_host`; it only copies that value onto
  # `ip` when it looks like an address, and JSON may omit a blank `ip`. When
  # the direct `ip` is blank we recover a valid-IP `ansible_host` from AWX
  # metadata so the device reconciles with the same host seen by
  # sweep/agent/proxmox.
  #
  # Current plugin payloads carry `ansible_host` as a sibling of the join keys
  # and do not emit the secret-capable `variables` blob. Older in-flight
  # payloads still wrap it in stringified `variables`. A host whose
  # `ansible_host` is a DNS name stays IP-less — we never fabricate an address.
  defp device_ip(device) do
    ip = string_value(device, ["ip", "ip_address", "ipAddress"])
    if valid_ip?(ip), do: ip, else: awx_ansible_host_ip(device)
  end

  defp awx_ansible_host_ip(device) do
    candidates = [
      awx_metadata(device),
      map_value(device, ["metadata"]),
      device
    ]

    host =
      Enum.find_value(candidates, fn
        map when is_map(map) -> awx_ansible_host_value(map)
        _ -> nil
      end)

    if is_binary(host) and valid_ip?(host), do: host
  end

  defp awx_ansible_host_value(awx) do
    case string_value(awx, ["ansible_host", "ansible_ssh_host"]) do
      host when is_binary(host) ->
        host

      _ ->
        case Map.get(awx, "variables") || Map.get(awx, :variables) do
          raw when is_binary(raw) -> ansible_host_from_variables(raw)
          raw when is_map(raw) -> string_value(raw, ["ansible_host", "ansible_ssh_host"])
          _ -> nil
        end
    end
  end

  defp awx_metadata(device) do
    case map_value(device, ["metadata"]) do
      metadata when is_map(metadata) -> map_value(metadata, ["awx"])
      _ -> nil
    end
  end

  # AWX returns a host's `variables` as a stringified JSON object or YAML lines.
  # Decode it and read `ansible_host` (or the legacy `ansible_ssh_host`).
  defp ansible_host_from_variables(raw) do
    trimmed = String.trim(raw)

    if trimmed == "" do
      nil
    else
      decoded = HypervisorEnrichmentIngestor.parse_awx_variables(trimmed)
      string_value(decoded, ["ansible_host", "ansible_ssh_host"])
    end
  end

  defp valid_ip?(value) when is_binary(value) do
    case value |> String.trim() |> String.to_charlist() |> :inet.parse_address() do
      {:ok, _address} -> true
      _ -> false
    end
  end

  defp valid_ip?(_value), do: false

  defp discovery_facts(device, metadata) do
    map_value(device, ["facts"]) ||
      map_value(device, ["canonical_facts"]) ||
      map_value(metadata, ["facts"]) ||
      map_value(metadata, ["canonical_facts"]) ||
      %{}
  end

  defp device_metadata(device, envelope, payload) do
    location = map_value(device, ["location"])
    envelope_metadata = map_value(envelope, ["metadata"]) || %{}

    base =
      device
      |> map_value(["metadata"])
      |> Kernel.||(%{})
      |> stringify_map()
      |> enrich_awx_proxmox_metadata(device, envelope)

    base
    |> drop_blank("integration_id")
    |> maybe_put_new("integration_type", string_value(envelope, ["source"]) || "plugin")
    |> maybe_put_new("integration_id", integration_id(device, envelope))
    |> maybe_put("plugin_discovery_schema", @schema)
    |> maybe_put("plugin_discovery_source", string_value(envelope, ["source"]))
    |> maybe_put("plugin_inventory_snapshot", Map.get(envelope_metadata, "snapshot_complete"))
    |> maybe_put("collection_id", string_value(envelope, ["collection_id", "collectionId"]))
    |> maybe_put("reference_hash", string_value(envelope, ["reference_hash", "referenceHash"]))
    |> maybe_put("vendor_name", string_value(device, ["vendor_name", "vendorName", "vendor"]))
    |> maybe_put("model", string_value(device, ["model"]))
    |> maybe_put(
      "serial_number",
      string_value(device, ["serial", "serial_number", "serialNumber"])
    )
    |> maybe_put("device_type", string_value(device, ["type", "device_type", "deviceType"]))
    |> maybe_put("device_role", string_value(device, ["role", "device_role", "deviceRole"]))
    |> maybe_put("status", string_value(device, ["status"]))
    |> maybe_put("site_code", string_value(location, ["site_code", "siteCode", "iata"]))
    |> maybe_put("site_name", string_value(location, ["site_name", "siteName", "name"]))
    |> maybe_put("latitude", number_value(location, ["latitude", "lat"]))
    |> maybe_put("longitude", number_value(location, ["longitude", "lon", "lng"]))
    |> maybe_put("plugin_result_summary", string_value(payload, ["summary"]))
    |> maybe_put("os_name", string_value(device, ["os_name", "osName"]) || os_field(base, "name"))
    |> maybe_put(
      "os_version",
      string_value(device, ["os_version", "osVersion"]) || os_field(base, "version")
    )
    |> maybe_put(
      "firmware_version",
      string_value(device, ["firmware_version", "firmwareVersion"]) ||
        string_value(base, ["firmware_version"])
    )
    |> maybe_put("sys_contact", string_value(device, ["contact"]) || owner_name(base))
    |> maybe_put(
      "is_managed",
      bool_value(device, ["is_managed", "isManaged"]) || bool_value(base, ["is_managed"])
    )
    |> maybe_put(
      "geographical_location",
      string_value(location, ["geographical_location"]) ||
        string_value(base, ["geographical_location"]) ||
        string_value(map_value(base, ["source_metadata"]) || %{}, ["geographical_location"])
    )
  end

  defp os_field(metadata, key) when is_map(metadata) do
    case map_value(metadata, ["os"]) do
      os when is_map(os) -> string_value(os, [key])
      _ -> string_value(metadata, [key])
    end
  end

  defp os_field(_metadata, _key), do: nil

  defp owner_name(metadata) when is_map(metadata) do
    case map_value(metadata, ["owner"]) do
      owner when is_map(owner) -> string_value(owner, ["name"])
      _ -> nil
    end
  end

  defp owner_name(_metadata), do: nil

  defp managed_value(device, metadata) do
    case bool_value(device, ["is_managed", "isManaged"]) do
      nil ->
        case bool_value(metadata, ["is_managed", "isManaged"]) do
          nil -> managed_from_status(string_value(device, ["status"]))
          value -> value
        end

      value ->
        value
    end
  end

  defp managed_from_status(status) when is_binary(status) do
    case String.downcase(String.trim(status)) do
      "managed" -> true
      "unmanaged" -> false
      _ -> nil
    end
  end

  defp managed_from_status(_status), do: nil

  defp integration_id(device, envelope) do
    metadata = map_value(device, ["metadata"]) || %{}

    sources = [
      {metadata, "integration_id"},
      {metadata, "integrationId"},
      {device, "integration_id"},
      {device, "integrationId"}
    ]

    case Enum.find(sources, fn {map, key} -> present?(Map.get(map, key)) end) do
      nil -> prefixed_identifier(envelope, device)
      {map, key} -> explicit_integration_id(Map.get(map, key))
    end
  end

  defp explicit_integration_id(value) when is_binary(value), do: String.trim(value)
  defp explicit_integration_id(value), do: value

  # Key preference: serial > stable hardware id > normalized universally
  # administered unicast MAC. Names and locally administered or multicast MACs
  # never key a derived integration_id (see moduledoc).
  defp prefixed_identifier(envelope, device) do
    source = string_value(envelope, ["source"]) || "plugin"
    kind = string_value(device, ["type", "kind", "role"]) || "device"

    value =
      first_present([
        string_value(device, ["serial", "serial_number", "serialNumber"]),
        stable_hardware_id(device),
        universal_unicast_mac(
          device_macs(
            map_value(device, ["metadata"]),
            string_value(device, ["mac", "mac_address", "macAddress"])
          )
        )
      ])

    if present?(value), do: "#{source}:#{kind}:#{value}"
  end

  defp universal_unicast_mac(macs) do
    Enum.find(macs, &(not Mac.locally_administered_mac?(&1) and not Mac.multicast_mac?(&1)))
  end

  defp stable_hardware_id(device) do
    string_value(device, [
      "hardware_id",
      "hardwareId",
      "hw_id",
      "hwId",
      "machine_id",
      "machineId",
      "chassis_id",
      "chassisId",
      "chassis_serial",
      "chassisSerial",
      "asset_tag",
      "assetTag",
      "uuid",
      "hardware_uuid",
      "hardwareUuid"
    ])
  end

  defp device_tags(device) do
    device
    |> map_value(["labels", "tags"])
    |> stringify_map()
  end

  defp partition_value(status) do
    case status[:partition] || status["partition"] do
      value when is_binary(value) and value != "" -> value
      _ -> "default"
    end
  end

  defp list_value(map, keys) when is_map(map) do
    case value_for(map, keys) do
      value when is_list(value) -> Enum.filter(value, &is_map/1)
      _ -> []
    end
  end

  defp list_value(_map, _keys), do: []

  defp map_value(map, keys) when is_map(map) do
    case value_for(map, keys) do
      value when is_map(value) -> value
      _ -> nil
    end
  end

  defp map_value(_map, _keys), do: nil

  defp string_value(map, keys) when is_map(map) do
    case value_for(map, keys) do
      nil ->
        nil

      value when is_binary(value) ->
        value |> String.trim() |> blank_to_nil()

      value when is_atom(value) ->
        value |> Atom.to_string() |> String.trim() |> blank_to_nil()

      value when is_integer(value) ->
        Integer.to_string(value)

      value when is_float(value) ->
        Float.to_string(value)

      _ ->
        nil
    end
  end

  defp string_value(_map, _keys), do: nil

  defp bool_value(map, keys) when is_map(map) do
    case value_for(map, keys) do
      value when is_boolean(value) ->
        value

      value when is_binary(value) ->
        String.downcase(String.trim(value)) in ["true", "up", "ok", "online"]

      _ ->
        nil
    end
  end

  defp bool_value(_map, _keys), do: nil

  defp number_value(map, keys) when is_map(map) do
    case value_for(map, keys) do
      value when is_integer(value) ->
        value / 1

      value when is_float(value) ->
        value

      value when is_binary(value) ->
        case Float.parse(String.trim(value)) do
          {parsed, _rest} -> parsed
          :error -> nil
        end

      _ ->
        nil
    end
  end

  defp number_value(_map, _keys), do: nil

  defp value_for(map, keys) do
    Enum.find_value(keys, fn key ->
      Map.get(map, key) || Map.get(map, to_string(key))
    end)
  end

  defp stringify_map(map) when is_map(map) do
    Enum.reduce(map, %{}, fn {key, value}, acc ->
      Map.put(acc, to_string(key), value)
    end)
  end

  defp stringify_map(_map), do: %{}

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, _key, ""), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  defp drop_blank(map, key) do
    if present?(Map.get(map, key)), do: map, else: Map.delete(map, key)
  end

  defp maybe_put_new(map, _key, nil), do: map
  defp maybe_put_new(map, _key, ""), do: map
  defp maybe_put_new(map, key, value), do: Map.put_new(map, key, value)

  defp first_present(values), do: Enum.find(values, &present?/1)

  defp present?(value) when is_binary(value), do: String.trim(value) != ""
  defp present?(nil), do: false
  defp present?(_value), do: true

  defp blank_to_nil(""), do: nil
  defp blank_to_nil(value), do: value

  defp enrich_awx_proxmox_metadata(base, device, envelope) when is_map(base) and is_map(device) do
    merged_input = Map.merge(stringify_map(device), base)

    if awx_context?(base, merged_input, envelope) do
      case HypervisorEnrichmentIngestor.extract_awx_proxmox_info(merged_input) do
        nil -> base
        info -> apply_awx_proxmox_info(base, info)
      end
    else
      base
    end
  end

  defp enrich_awx_proxmox_metadata(base, _device, _envelope), do: base

  defp awx_context?(base, merged_input, envelope) do
    envelope_source = String.downcase(to_string(string_value(envelope || %{}, ["source"]) || ""))

    Map.has_key?(base, "awx") or
      envelope_source == "awx" or
      String.downcase(to_string(Map.get(base, "integration_type") || "")) == "awx" or
      String.downcase(to_string(Map.get(merged_input, "source") || "")) == "awx" or
      Enum.any?(
        [
          "proxmox_vmid",
          "proxmox_node",
          "proxmox_vmtype",
          "ansible_host",
          "ansible_ssh_host",
          "variables"
        ],
        &present?(Map.get(merged_input, &1))
      )
  end

  defp apply_awx_proxmox_info(base, info) do
    awx =
      case Map.get(base, "awx") do
        map when is_map(map) -> stringify_map(map)
        _ -> %{}
      end

    updated_awx =
      awx
      |> maybe_put_new("proxmox_vmid", info.vmid)
      |> maybe_put_new("proxmox_node", info.node)
      |> maybe_put_new("proxmox_vmtype", info.vmtype)
      |> maybe_put_new("ansible_host", info.ip)

    base =
      if map_size(updated_awx) > 0 do
        Map.put(base, "awx", updated_awx)
      else
        base
      end

    merge_awx_proxmox_macs(base, info.macs)
  end

  defp merge_awx_proxmox_macs(base, []), do: base

  defp merge_awx_proxmox_macs(base, macs) when is_list(macs) do
    existing_macs =
      case Map.get(base, "mac_addresses") do
        list when is_list(list) -> list
        _ -> []
      end

    combined_macs =
      (existing_macs ++ macs)
      |> Enum.map(&IdentityReconciler.normalize_mac/1)
      |> Enum.filter(&present?/1)
      |> Enum.uniq()

    if combined_macs == [] do
      base
    else
      Map.put(base, "mac_addresses", combined_macs)
    end
  end

  defp awx_update?(update) when is_map(update) do
    source = String.downcase(to_string(Map.get(update, "source") || ""))
    metadata = Map.get(update, "metadata") || %{}
    integration_type = String.downcase(to_string(Map.get(metadata, "integration_type") || ""))

    source == "awx" or integration_type == "awx" or is_map(Map.get(metadata, "awx"))
  end

  defp awx_update?(_update), do: false

  defp enrich_and_reconcile_awx_updates(updates, actor) when is_list(updates) do
    if Enum.any?(updates, &awx_update?/1) do
      do_enrich_and_reconcile_awx_updates(updates, actor)
    else
      updates
    end
  rescue
    e ->
      Logger.warning(
        "DeviceDiscoveryIngestor: AWX/Proxmox enrichment fallback after error: #{Exception.message(e)}"
      )

      updates
  end

  defp do_enrich_and_reconcile_awx_updates(updates, actor) do
    vmids =
      updates
      |> Enum.filter(&awx_update?/1)
      |> Enum.map(&awx_update_vmid/1)
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()

    guests_by_vmid = query_virtualization_guests_by_vmid(vmids)

    enriched_updates =
      Enum.map(updates, fn update ->
        if awx_update?(update) do
          attach_matching_virtualization_guest(update, guests_by_vmid)
        else
          {update, nil}
        end
      end)

    reconcile_awx_device_links(enriched_updates, actor)
  end

  defp awx_update_vmid(update) do
    metadata = Map.get(update, "metadata") || %{}

    case HypervisorEnrichmentIngestor.extract_awx_proxmox_info(metadata, Map.get(update, "ip")) do
      %{vmid: vmid} when is_integer(vmid) and vmid > 0 -> vmid
      _ -> nil
    end
  end

  defp query_virtualization_guests_by_vmid([]), do: %{}

  defp query_virtualization_guests_by_vmid(vmids) do
    sql = """
    SELECT g.provider_ref,
           g.vmid,
           COALESCE(g.metadata->>'node', h.name) AS node_name,
           g.device_uid,
           g.status,
           COALESCE(
             ARRAY(
               SELECT n.mac_address
               FROM platform.virtualization_network_interfaces n
               WHERE n.guest_id = g.id
                 AND n.mac_address IS NOT NULL
                 AND btrim(n.mac_address) <> ''
                 AND lower(COALESCE(n.name, '')) <> 'lo'
             ),
             ARRAY[]::text[]
           ) AS nic_macs,
           COALESCE(
             ARRAY(
               SELECT unnest(n.ip_addresses)
               FROM platform.virtualization_network_interfaces n
               WHERE n.guest_id = g.id
             ),
             ARRAY[]::text[]
           ) AS nic_ips
    FROM platform.virtualization_guests g
    LEFT JOIN platform.virtualization_hosts h ON h.id = g.host_id
    WHERE g.vmid = ANY($1::integer[])
    """

    case Repo.query(sql, [vmids]) do
      {:ok, %{rows: rows}} ->
        Enum.reduce(rows, %{}, fn [
                                    provider_ref,
                                    vmid,
                                    node_name,
                                    device_uid,
                                    status,
                                    nic_macs,
                                    nic_ips
                                  ],
                                  acc ->
          macs =
            nic_macs
            |> List.wrap()
            |> Enum.map(&IdentityReconciler.normalize_mac/1)
            |> Enum.filter(&present?/1)
            |> Enum.uniq()

          ips =
            nic_ips
            |> List.wrap()
            |> Enum.map(fn raw ->
              raw |> to_string() |> String.split("/", parts: 2) |> hd() |> String.trim()
            end)
            |> Enum.filter(&valid_ip?/1)
            |> Enum.reject(&GuestAddress.host_internal_address?(%{name: "eth0"}, &1))
            |> Enum.uniq()

          entry = %{
            provider_ref: provider_ref,
            vmid: vmid,
            node: node_name,
            device_uid: device_uid,
            status: status,
            macs: macs,
            ips: ips
          }

          Map.update(acc, vmid, [entry], &[entry | &1])
        end)

      _ ->
        %{}
    end
  end

  # The guest's (node, VMID) only narrows the candidates: Proxmox clusters reuse node names and
  # VMIDs, and an AWX host does not say which cluster it came from. The host binds to a guest
  # only on evidence unique to the machine (see `select_matching_guest/3`), and the binding
  # carries over only the guest's universally administered MACs.
  defp attach_matching_virtualization_guest(update, guests_by_vmid) do
    metadata = Map.get(update, "metadata") || %{}
    info = HypervisorEnrichmentIngestor.extract_awx_proxmox_info(metadata, Map.get(update, "ip"))

    case info do
      %{vmid: vmid} when is_integer(vmid) and vmid > 0 ->
        candidates = Map.get(guests_by_vmid, vmid, [])

        matching =
          Enum.filter(candidates, fn guest ->
            is_nil(info.node) or is_nil(guest.node) or
              String.downcase(to_string(info.node)) == String.downcase(to_string(guest.node))
          end)

        case select_matching_guest(matching, update, info) do
          nil ->
            {update, nil}

          guest ->
            existing_macs =
              case Map.get(metadata, "mac_addresses") do
                list when is_list(list) -> list
                _ -> []
              end

            macs =
              ([Map.get(update, "mac") | existing_macs] ++ hardware_macs(guest.macs))
              |> Enum.map(&IdentityReconciler.normalize_mac/1)
              |> Enum.filter(&present?/1)
              |> Enum.uniq()

            # The guest's strongest address (`Address.best/1`: a usable IPv4 over any
            # IPv6, a link-local only when nothing is routable), not its first.
            ip = Map.get(update, "ip") || Address.best(guest.ips)

            updated_metadata =
              if macs == [] do
                metadata
              else
                Map.put(metadata, "mac_addresses", macs)
              end

            updated =
              update
              |> maybe_put("ip", ip)
              |> maybe_put("mac", Map.get(update, "mac") || List.first(macs))
              |> Map.put("metadata", updated_metadata)

            {updated, guest}
        end

      _ ->
        {update, nil}
    end
  end

  # A guest is the AWX host's machine when the guest reports the address the host declares, or
  # shares a universally administered MAC with it, and no universally administered MAC
  # contradicts it. That holds for a lone candidate too. No such guest, or more than one, binds
  # none: the AWX record stays unlinked rather than guessing.
  defp select_matching_guest(candidates, update, info) when is_list(candidates) do
    update_ip = Map.get(update, "ip") || info.ip

    update_macs =
      ([Map.get(update, "mac") | List.wrap(get_in(update, ["metadata", "mac_addresses"]))] ++
         info.macs)
      |> hardware_macs()
      |> MapSet.new()

    case Enum.filter(candidates, &guest_identifies_host?(&1, update_ip, update_macs)) do
      [guest] -> guest
      _none_or_ambiguous -> nil
    end
  end

  defp guest_identifies_host?(guest, update_ip, update_macs) do
    guest_macs = guest.macs |> hardware_macs() |> MapSet.new()
    macs_overlap? = not MapSet.disjoint?(update_macs, guest_macs)
    address_reported? = present?(update_ip) and update_ip in guest.ips

    (macs_overlap? or address_reported?) and not Mac.distinct_hardware?(update_macs, guest_macs)
  end

  # Universally administered MACs only, normalized. A locally administered MAC is not unique to a
  # machine (a CNI gives every node's veth the same one), so it never binds or corroborates.
  defp hardware_macs(macs) do
    macs
    |> List.wrap()
    |> Enum.map(&IdentityReconciler.normalize_mac/1)
    |> Enum.filter(&present?/1)
    |> Enum.reject(&Mac.locally_administered_mac?/1)
    |> Enum.uniq()
  end

  defp reconcile_awx_device_links(enriched_updates, actor) do
    Enum.map(enriched_updates, fn
      {update, guest} ->
        if awx_update?(update) do
          reconcile_one_awx_update(update, guest, actor)
        else
          update
        end
    end)
  end

  # An AWX host record describes a host, so the live device that holds that host's network
  # identity (a swept, mapped or agent-managed device) is the richer record: it survives and the
  # AWX record merges into it. A linked Proxmox guest device survives over both.
  defp reconcile_one_awx_update(update, guest, actor) do
    partition = Map.get(update, "partition") || "default"
    metadata = Map.get(update, "metadata") || %{}
    integration_id = Map.get(metadata, "integration_id")
    legacy_ids = List.wrap(Map.get(metadata, "legacy_integration_ids"))
    ip = Map.get(update, "ip")

    macs =
      [Map.get(update, "mac") | List.wrap(Map.get(metadata, "mac_addresses"))]
      |> Enum.map(&IdentityReconciler.normalize_mac/1)
      |> Enum.filter(&present?/1)
      |> Enum.uniq()

    guest_uid =
      if is_map(guest) and is_binary(guest.device_uid) and
           String.starts_with?(guest.device_uid, "sr:") do
        live_device_uid(guest.device_uid)
      end

    existing_awx_uid =
      lookup_awx_integration_owner([integration_id | legacy_ids], partition)

    holder =
      lookup_corroborated_network_holder(ip, macs, %{
        partition: partition,
        anchor_uid: guest_uid || existing_awx_uid,
        guest_anchored?: guest != nil,
        host_name: awx_host_name(update, metadata)
      })

    holder_uid = holder && holder.uid

    candidate_uids =
      [guest_uid, holder_uid, existing_awx_uid]
      |> Enum.filter(&is_binary/1)
      |> Enum.uniq()

    case candidate_uids do
      [] ->
        update

      [survivor_uid | rest] ->
        merge_opts = [
          actor: actor,
          reason: if(guest, do: "awx_proxmox_network_match", else: "awx_host_network_match"),
          details: %{
            "awx_integration_id" => integration_id,
            "guest_provider_ref" => guest && guest.provider_ref,
            "corroboration" => holder && holder.corroboration
          }
        ]

        # A pair the merge guards hold as different machines is never proposed: it would be
        # refused again on every sync, and recorded as blocked each time. That happens when the
        # record holding this AWX host's integration id is not the machine its address or MAC
        # names, as after a split of two same-named guests. The AWX update then stays where its
        # integration id is, as a refused merge left it; no other device is tried in its place.
        merged_uids =
          rest
          |> Enum.reject(&MergeEngine.distinct_machines_violation(&1, survivor_uid, actor))
          |> Enum.filter(fn source_uid ->
            IdentityReconciler.merge_devices(source_uid, survivor_uid, merge_opts) == :ok
          end)

        if is_nil(existing_awx_uid) or existing_awx_uid in merged_uids do
          Map.put(update, "device_id", survivor_uid)
        else
          update
        end
    end
  end

  defp awx_host_name(update, metadata) do
    first_present([
      Map.get(update, "hostname"),
      get_in(metadata, ["awx", "host_name"])
    ])
  end

  defp live_device_uid(uid) when is_binary(uid) do
    case Repo.query(
           "SELECT uid FROM platform.ocsf_devices WHERE uid = $1 AND deleted_at IS NULL LIMIT 1",
           [uid]
         ) do
      {:ok, %{rows: [[found]]}} -> found
      _ -> nil
    end
  end

  defp lookup_awx_integration_owner(ids, partition) do
    clean_ids =
      ids
      |> Enum.filter(&present?/1)
      |> Enum.uniq()

    if clean_ids == [] do
      nil
    else
      sql = """
      SELECT di.device_id
      FROM platform.device_identifiers di
      JOIN platform.ocsf_devices d ON d.uid = di.device_id AND d.deleted_at IS NULL
      WHERE di.identifier_type = 'integration_id'
        AND di.identifier_value = ANY($1::text[])
        AND COALESCE(di.partition, 'default') = $2
      ORDER BY di.last_seen DESC NULLS LAST
      LIMIT 1
      """

      case Repo.query(sql, [clean_ids, partition]) do
        {:ok, %{rows: [[uid]]}} -> uid
        _ -> nil
      end
    end
  end

  # Only a universally administered MAC finds a holder by MAC. Every MAC still counts against an
  # address holder whose MACs it contradicts.
  defp lookup_corroborated_network_holder(ip, macs, context) do
    case hardware_macs(macs) do
      [_ | _] = hardware ->
        lookup_mac_holder(hardware, context) ||
          if(present?(ip), do: lookup_ip_holder(ip, macs, context))

      [] ->
        if present?(ip), do: lookup_ip_holder(ip, macs, context)
    end
  end

  # The claim an AWX record makes on a matched device. Anchored to a Proxmox guest, the guest
  # device survives, and a guest is a managed child asset that must not absorb an agent-managed
  # device. Otherwise, once a MAC match or an address plus host name agreement identifies the
  # device as the AWX host itself, the record is that host's inventory record.
  defp awx_claim_type(%{guest_anchored?: true}, _host_identified?), do: :managed_child_asset
  defp awx_claim_type(_context, true), do: :host_inventory_record
  defp awx_claim_type(_context, false), do: :managed_child_asset

  defp claimable_holder?(device, claim_type, anchor_uid) do
    DeviceClaimPolicy.reusable_for_claim?(device, claim_type) and
      (is_nil(anchor_uid) or device.uid == anchor_uid or
         SourceAuthorityGuard.ensure_merge_allowed([device.uid, anchor_uid]) == :ok)
  end

  defp lookup_mac_holder(macs, context) do
    # Each arm is served by an index: the MAC tokens of `ocsf_devices.mac` (migration
    # 20260709210000; the token expression must match the index), then the exact comparison;
    # and the MAC identifier rows. The macs are normalized (`IdentityReconciler.normalize_mac/1`),
    # so a device MAC equal to one, separators replaced, also carries it as a token.
    sql = """
    SELECT d.uid, d.agent_id, COALESCE(d.discovery_sources, ARRAY[]::text[]), COALESCE(d.metadata, '{}'::jsonb)
    FROM platform.ocsf_devices d
    WHERE d.deleted_at IS NULL
      AND d.partition = $2
      AND d.uid IN (
        SELECT m.uid
        FROM platform.ocsf_devices m
        WHERE m.mac IS NOT NULL
          AND regexp_split_to_array(upper(translate(m.mac, ':-.', '')), '[,;[:space:]]+')
              && CAST($1 AS text[])
          AND upper(replace(replace(btrim(m.mac), '-', ':'), '.', ':')) = ANY($1::text[])
        UNION
        SELECT di.device_id
        FROM platform.device_identifiers di
        WHERE di.identifier_type = 'mac'
          AND di.identifier_value = ANY($1::text[])
      )
    LIMIT 1
    """

    case Repo.query(sql, [macs, context.partition]) do
      {:ok, %{rows: [[uid, agent_id, discovery_sources, metadata]]}} ->
        device = %Device{
          uid: uid,
          agent_id: agent_id,
          discovery_sources: List.wrap(discovery_sources),
          metadata: metadata || %{}
        }

        if claimable_holder?(device, awx_claim_type(context, true), context.anchor_uid) do
          %{uid: uid, corroboration: "mac"}
        end

      _ ->
        nil
    end
  end

  # The address is compared as stored, which the live-address index (`partition`, `ip`) serves:
  # every writer of `ocsf_devices.ip` trims it (the sync normalizer and the Ash attribute).
  defp lookup_ip_holder(ip, awx_macs, context) do
    sql = """
    SELECT d.uid,
           d.agent_id,
           COALESCE(d.discovery_sources, ARRAY[]::text[]),
           COALESCE(d.metadata, '{}'::jsonb),
           d.hostname,
           d.mac,
           COALESCE(
             ARRAY(
               SELECT di.identifier_value
               FROM platform.device_identifiers di
               WHERE di.device_id = d.uid AND di.identifier_type = 'mac'
             ),
             ARRAY[]::text[]
           ) AS device_macs
    FROM platform.ocsf_devices d
    WHERE d.deleted_at IS NULL
      AND d.partition = $2
      AND d.ip = $1
      AND d.ip <> ''
    LIMIT 1
    """

    case Repo.query(sql, [ip, context.partition]) do
      {:ok, %{rows: [[uid, agent_id, discovery_sources, metadata, hostname, d_mac, device_macs]]}} ->
        device = %Device{
          uid: uid,
          agent_id: agent_id,
          discovery_sources: List.wrap(discovery_sources),
          metadata: metadata || %{}
        }

        holder_macs =
          [d_mac | List.wrap(device_macs)]
          |> Enum.map(&IdentityReconciler.normalize_mac/1)
          |> Enum.filter(&present?/1)
          |> MapSet.new()

        host_name_agrees? = host_labels_agree?(context.host_name, hostname)

        corroboration =
          ip_holder_corroboration(
            MapSet.new(awx_macs),
            holder_macs,
            context.guest_anchored?,
            host_name_agrees?
          )

        if corroboration &&
             claimable_holder?(
               device,
               awx_claim_type(context, host_name_agrees?),
               context.anchor_uid
             ) do
          %{uid: uid, corroboration: corroboration}
        end

      _ ->
        nil
    end
  end

  # An address match alone is weak: the address may have moved to another host. It is accepted
  # when the host names agree, when the MAC sets overlap, when a Proxmox guest links the record
  # and the holder is MAC-anchored, or when the holder carries no MAC that could contradict it.
  # Only a universally administered MAC overlap counts as a MAC match. A MAC contradiction refuses
  # the match whatever else agrees: disjoint MAC sets contradict, and so do disjoint universally
  # administered subsets, so a shared locally administered MAC cannot hide distinct hardware.
  defp ip_holder_corroboration(awx_macs, holder_macs, guest_anchored?, host_name_agrees?) do
    mac_contradicts? =
      (MapSet.size(awx_macs) > 0 and MapSet.size(holder_macs) > 0 and
         MapSet.disjoint?(awx_macs, holder_macs)) or
        Mac.distinct_hardware?(
          Mac.universal_macs(MapSet.to_list(awx_macs)),
          Mac.universal_macs(MapSet.to_list(holder_macs))
        )

    macs_overlap? =
      awx_macs
      |> MapSet.intersection(holder_macs)
      |> Enum.any?(&(not Mac.locally_administered_mac?(&1)))

    cond do
      mac_contradicts? -> nil
      host_name_agrees? -> "ip_host_name"
      macs_overlap? -> "mac"
      MapSet.size(holder_macs) == 0 -> "ip_unanchored_holder"
      guest_anchored? -> "ip_proxmox"
      true -> nil
    end
  end

  # Host names agree when their first DNS labels are equal ignoring case, so `host01`,
  # `HOST01` and `host01.example.com` agree. A blank name or an address never agrees.
  defp host_labels_agree?(left, right) do
    left_label = host_label(left)
    left_label != nil and left_label == host_label(right)
  end

  defp host_label(name) when is_binary(name) do
    trimmed = String.trim(name)

    label =
      trimmed
      |> String.split(".", parts: 2)
      |> List.first()
      |> String.downcase()

    if label != "" and not valid_ip?(trimmed), do: label
  end

  defp host_label(_name), do: nil
end
