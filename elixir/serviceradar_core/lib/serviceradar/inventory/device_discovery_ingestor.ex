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
  alias ServiceRadar.Inventory.DeviceLocation
  alias ServiceRadar.Inventory.DeviceSourceObservationIngestor
  alias ServiceRadar.Inventory.HypervisorEnrichmentIngestor
  alias ServiceRadar.Inventory.Identity.Address
  alias ServiceRadar.Inventory.Identity.AwxSourceRetirementWorker
  alias ServiceRadar.Inventory.Identity.DecisionLog
  alias ServiceRadar.Inventory.Identity.GuestAddress
  alias ServiceRadar.Inventory.Identity.Ids
  alias ServiceRadar.Inventory.Identity.Mac
  alias ServiceRadar.Inventory.Identity.MergeEngine
  alias ServiceRadar.Inventory.Identity.SourceAuthorityGuard
  alias ServiceRadar.Inventory.Identity.SourceCorroboration
  alias ServiceRadar.Inventory.IdentityReconciler
  alias ServiceRadar.Inventory.IntegrationIdentity
  alias ServiceRadar.Inventory.Sync.Normalize
  alias ServiceRadar.Inventory.Sync.SourcePolicy
  alias ServiceRadar.Inventory.SyncIngestor
  alias ServiceRadar.Observability.PluginResultHandlerOutcome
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
    payload = sanitize_awx_payload(payload)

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
      availability_evidence: availability_observation(status),
      plugin_status: status
    }

    with :ok <- membership_preflight.(payload, %{actor: actor}),
         {:ok, process_batches} <-
           preflight_source_observation_batches(
             discovery_batches,
             context,
             source_observation_preflight
           ),
         updates = Enum.flat_map(process_batches, & &1.updates),
         {:ok, state_events, awx_skipped} <-
           sync_devices_if_present(updates, device_context, device_sync),
         total_skipped = skipped_count + awx_skipped,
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
             no_identity_evidence: total_skipped
           }}

        :ok when serialize_awx? ->
          {:ok,
           %{
             notifications: [],
             state_events: state_events,
             no_identity_evidence: total_skipped
           }}

        :ok ->
          finalize_no_identity_evidence(total_skipped, status)

        result ->
          result
      end
    end
  end

  defp sync_device_inventory(updates, context) when is_list(updates) do
    case enrich_and_reconcile_awx_updates(updates, context.actor) do
      {:ok, admitted_updates, awx_skipped} ->
        ingest_admitted_updates(admitted_updates, awx_skipped, context)

      {:error, _reason} = error ->
        error
    end
  end

  defp ingest_admitted_updates(admitted_updates, awx_skipped, context) do
    if admitted_updates == [] do
      {:ok, [], awx_skipped}
    else
      opts = [
        actor: context.actor,
        availability_evidence: context.availability_evidence,
        plugin_status: context.plugin_status
      ]

      opts =
        if context.serialize_awx?,
          do: Keyword.merge(opts, batch_concurrency: 1, defer_state_events?: true),
          else: opts

      case SyncIngestor.ingest_updates(admitted_updates, opts) do
        :ok -> {:ok, [], awx_skipped}
        {:ok, effects} when is_list(effects) -> {:ok, effects, awx_skipped}
        other -> other
      end
    end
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

  defp sync_devices_if_present([], _context, _device_sync), do: {:ok, [], 0}

  defp sync_devices_if_present(updates, context, device_sync) do
    case device_sync.(updates, context) do
      :ok ->
        {:ok, [], 0}

      {:ok, effects} when context.serialize_awx? and is_list(effects) ->
        {:ok, effects, 0}

      {:ok, effects, extra_skipped} when is_list(effects) and is_integer(extra_skipped) ->
        {:ok, effects, extra_skipped}

      {:error, _reason} = error ->
        error

      other ->
        {:error, {:invalid_device_sync_result, other}}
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
      "facts" => discovery_facts(device, metadata)
    }

    if strong_enough?(update) do
      {:ok, update}
    else
      {:skip, :no_identity_evidence}
    end
  end

  defp first_metadata_mac(metadata), do: metadata |> device_macs(nil) |> List.first()

  defp device_macs(metadata, primary),
    do: Ids.extract_mac_values(%{mac: primary}, metadata || %{})

  defp strong_enough?(update) do
    if awx_update?(update) do
      metadata = Map.get(update, "metadata") || %{}
      awx_scoped_primary(metadata) != nil or admissible_awx_macs(update) != []
    else
      normalized = Normalize.normalize_update(update)
      ids = SourcePolicy.effective_identifiers(%{normalized | mac: nil})

      Ids.serviceradar_uuid?(normalized.device_id) or
        Ids.service_device_id?(normalized.device_id) or
        Ids.has_strong_identifier?(ids) or
        Ids.extract_mac_values(normalized, normalized.metadata) != [] or
        valid_ip?(ids.ip)
    end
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
          raw when is_binary(raw) -> AwxMembershipReconciler.ansible_host_from_variables(raw)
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
    inherited = with_inherited_source(envelope, payload)
    source = string_value(inherited, ["source"])

    base =
      device
      |> map_value(["metadata"])
      |> Kernel.||(%{})
      |> stringify_map()
      |> enrich_awx_proxmox_metadata(device, inherited)
      |> Normalize.strip_retired_awx_ids()
      |> maybe_put_awx_memberships()

    base
    |> drop_blank("integration_id")
    |> maybe_put_new("integration_type", source || "plugin")
    |> maybe_put_new("integration_id", integration_id(device, envelope))
    |> maybe_put("plugin_discovery_schema", @schema)
    |> maybe_put("plugin_discovery_source", source)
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
    |> put_discovery_location(location, source)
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

    case Enum.find(sources, fn {map, key} ->
           value = Map.get(map, key)
           present?(value) and not IntegrationIdentity.awx_host_legacy?(value)
         end) do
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

    # AWX source keys are strictly controller-scoped (`awx:v2:<controller>:host:<id>`).
    # Never derive `awx:host:<value>` (which overlaps the retired name-keyed prefix).
    if String.downcase(source) == "awx" do
      nil
    else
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

  defp partition_value(status), do: optional_partition(status) || "default"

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

  defp put_discovery_location(metadata, location, source) do
    {raw_lat, raw_lon} = incoming_coordinates(location, metadata)

    metadata =
      metadata
      |> Map.drop(["latitude", "longitude", "location_source", "location_pinned"])
      |> maybe_put("site_code", string_value(location, ["site_code", "siteCode", "iata"]))
      |> maybe_put("site_name", string_value(location, ["site_name", "siteName", "name"]))

    case DeviceLocation.validate_coordinates(raw_lat, raw_lon) do
      {:ok, {lat, lon}} ->
        metadata
        |> Map.put("latitude", lat)
        |> Map.put("longitude", lon)
        |> maybe_put("location_source", DeviceLocation.normalize_sync_source(source))

      {:error, _reason} ->
        metadata
    end
  end

  defp incoming_coordinates(location, metadata) when is_map(location) do
    loc_lat = value_for(location, ["latitude", "lat"])
    loc_lon = value_for(location, ["longitude", "lon", "lng"])
    meta_lat = Map.get(metadata, "latitude")
    meta_lon = Map.get(metadata, "longitude")

    cond do
      not is_nil(loc_lat) and not is_nil(loc_lon) ->
        {loc_lat, loc_lon}

      not is_nil(meta_lat) and not is_nil(meta_lon) ->
        {meta_lat, meta_lon}

      true ->
        {loc_lat, loc_lon}
    end
  end

  defp incoming_coordinates(_location, metadata) do
    {Map.get(metadata, "latitude"), Map.get(metadata, "longitude")}
  end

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

  defp maybe_put_new(map, key, value) do
    if present?(value) and not present?(Map.get(map, key)),
      do: Map.put(map, key, value),
      else: map
  end

  defp first_present(values), do: Enum.find(values, &present?/1)

  defp present?(value) when is_binary(value), do: String.trim(value) != ""
  defp present?(nil), do: false
  defp present?(_value), do: true

  defp blank_to_nil(""), do: nil
  defp blank_to_nil(value), do: value

  defp enrich_awx_proxmox_metadata(base, device, envelope) when is_map(base) and is_map(device) do
    merged_input = Map.merge(stringify_map(device), base)

    if awx_context?(base, merged_input, envelope) do
      merged_input
      |> split_mac_fields()
      |> HypervisorEnrichmentIngestor.extract_awx_proxmox_info()
      |> case do
        nil -> base
        info -> apply_awx_proxmox_info(base, info, extract_allowed_ansible_host(base, device))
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
      String.downcase(to_string(Map.get(merged_input, "source") || "")) == "awx"
  end

  @doc false
  @spec sanitize_awx_payload(map() | list()) :: map() | list()
  def sanitize_awx_payload(payload) when is_list(payload) do
    Enum.map(payload, &sanitize_awx_payload/1)
  end

  def sanitize_awx_payload(payload) when is_map(payload) do
    payload =
      if discovery_envelope?(payload) do
        sanitize_awx_envelope(payload, payload)
      else
        payload
      end

    Enum.reduce(["device_discovery", "deviceDiscovery", "discoveries"], payload, fn key, acc ->
      case Map.get(acc, key) do
        list when is_list(list) ->
          sanitized =
            Enum.map(list, fn
              entry when is_map(entry) ->
                if discovery_envelope?(entry),
                  do: sanitize_awx_envelope(entry, payload),
                  else: entry

              other ->
                other
            end)

          Map.put(acc, key, sanitized)

        _ ->
          acc
      end
    end)
  end

  def sanitize_awx_payload(payload), do: payload

  defp sanitize_awx_envelope(envelope, payload) do
    envelope = with_inherited_source(envelope, payload)

    Enum.reduce(["devices", "assets"], envelope, fn key, acc ->
      case Map.get(acc, key) do
        list when is_list(list) ->
          Map.put(acc, key, Enum.map(list, &sanitize_awx_device(&1, envelope)))

        _ ->
          acc
      end
    end)
  end

  # A discovery envelope without its own source under an AWX payload reports as AWX, as
  # `device_update/4` does.
  defp with_inherited_source(envelope, payload) do
    case {string_value(envelope, ["source"]), string_value(payload, ["source"])} do
      {nil, source} when is_binary(source) ->
        if String.downcase(source) == "awx",
          do: Map.put(envelope, "source", source),
          else: envelope

      _ ->
        envelope
    end
  end

  defp sanitize_awx_device(device, envelope) when is_map(device) do
    raw_metadata = map_value(device, ["metadata"]) || %{}
    base = stringify_map(raw_metadata)
    merged_input = Map.merge(stringify_map(device), base)

    if awx_context?(base, merged_input, envelope) do
      info =
        merged_input
        |> split_mac_fields()
        |> HypervisorEnrichmentIngestor.extract_awx_proxmox_info()

      ansible_host = extract_allowed_ansible_host(base, device)

      sanitized_meta =
        base
        |> apply_extracted_awx_info(info, ansible_host)
        |> strip_awx_variables()
        |> Normalize.strip_retired_awx_ids()
        |> maybe_put_awx_memberships()

      device
      |> Map.drop(["variables", :variables])
      |> Normalize.strip_retired_awx_ids()
      |> Map.put("metadata", sanitized_meta)
    else
      device
    end
  end

  defp sanitize_awx_device(device, _envelope), do: device

  defp extract_allowed_ansible_host(base, device) do
    awx = map_value(base, ["awx"])

    Enum.find_value([awx, base, device], fn
      map when is_map(map) -> awx_ansible_host_value(map)
      _ -> nil
    end)
  end

  defp apply_extracted_awx_info(base, info, ansible_host) do
    awx =
      case Map.get(base, "awx") do
        map when is_map(map) -> stringify_map(map)
        _ -> %{}
      end

    updated_awx =
      awx
      |> maybe_put_new("ansible_host", ansible_host)
      |> maybe_put_new("proxmox_vmid", info && info.vmid)
      |> maybe_put_new("proxmox_node", info && info.node)
      |> maybe_put_new("proxmox_vmtype", info && info.vmtype)
      |> Map.drop(["variables", :variables])

    base =
      if map_size(updated_awx) > 0 do
        Map.put(base, "awx", updated_awx)
      else
        Map.delete(base, "awx")
      end

    admissible_from_vars =
      case info do
        %{macs: macs} when is_list(macs) ->
          macs |> SourceCorroboration.hardware_macs() |> Enum.sort()

        _ ->
          []
      end

    merge_awx_proxmox_macs(base, admissible_from_vars)
  end

  defp strip_awx_variables(metadata) when is_map(metadata) do
    metadata
    |> Map.drop(["variables", :variables])
    |> case do
      %{"awx" => awx} = meta when is_map(awx) ->
        cleaned_awx = Map.drop(awx, ["variables", :variables])

        if map_size(cleaned_awx) == 0,
          do: Map.delete(meta, "awx"),
          else: Map.put(meta, "awx", cleaned_awx)

      meta ->
        meta
    end
  end

  defp split_mac_fields(input) when is_map(input) do
    input
    |> split_mac_values()
    |> update_map_value("awx", &split_mac_fields/1)
    |> update_map_value("variables", fn vars ->
      vars |> HypervisorEnrichmentIngestor.parse_awx_variables() |> split_mac_values()
    end)
  end

  defp split_mac_fields(other), do: other

  defp update_map_value(map, key, fun) do
    case Map.get(map, key) do
      nil -> map
      value when is_map(value) or is_binary(value) -> Map.put(map, key, fun.(value))
      _ -> map
    end
  end

  defp split_mac_values(map) when is_map(map) do
    Map.new(map, fn {key, value} ->
      if to_string(key) in ["mac_addresses", "proxmox_hwaddr"],
        do: {key, atomic_macs(value)},
        else: {key, value}
    end)
  end

  defp split_mac_values(other), do: other

  defp maybe_put_awx_memberships(metadata) do
    case IntegrationIdentity.awx_memberships(metadata) do
      memberships when map_size(memberships) == 0 -> metadata
      memberships -> Map.put(metadata, "awx_memberships", memberships)
    end
  end

  defp apply_awx_proxmox_info(base, info, ansible_host) do
    base
    |> apply_extracted_awx_info(info, ansible_host)
    |> strip_awx_variables()
  end

  defp merge_awx_proxmox_macs(base, []), do: base

  defp merge_awx_proxmox_macs(base, macs) when is_list(macs) do
    combined_macs =
      (List.wrap(Map.get(base, "mac_addresses")) ++ macs)
      |> Enum.flat_map(&Mac.normalize_mac_list/1)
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
      {:ok, updates, 0}
    end
  rescue
    e ->
      Logger.warning(
        "DeviceDiscoveryIngestor: AWX admission failed; refusing batch: #{Exception.message(e)}"
      )

      reraise e, __STACKTRACE__
  end

  # D15 three-phase AWX admission engine (partition-scoped, eligible endpoints only):
  #   Phase A: resolve scoped-primary owner, count all admissible MAC holders (device column,
  #            MAC identifier row, matching guest NIC) before claim eligibility, enforce claim
  #            type and merge guards, and propose any owner+unique-holder merge.
  #   Phase B: refuse same-batch competing claims of a previously unseen admissible MAC across
  #            distinct receivers (Q8) as a full MAC-set refusal, discarding proposed merges of
  #            refused observations, then execute the surviving merges.
  #   Phase C: finalize admitted/cleared MACs, resolve AWX-reported vs guest-inferred IP,
  #            refuse occupied or batch-contested addresses with alias suppression, emit
  #            `active_ip_conflict` claims, and emit D1 `awx_host_name` reviews only for
  #            AWX-reported addresses held by another eligible endpoint with agreeing label.
  # Every lookup is batched per partition; a failed lookup refuses the batch with an error.
  defp do_enrich_and_reconcile_awx_updates(updates, actor) do
    tagged =
      updates
      |> Enum.with_index()
      |> Enum.map(fn {update, index} ->
        if awx_update?(update),
          do: {:awx, index, prepare_awx_entry(update, index)},
          else: {:other, index, update}
      end)

    entries = for {:awx, _index, entry} <- tagged, do: entry

    with {:ok, unavailable} <- load_unavailable_receivers(entries),
         {:ok, owners} <- load_awx_scoped_owners(entries),
         {:ok, holders} <- load_awx_mac_holders(entries) do
      {entries, contested} =
        entries
        |> Enum.map(&Map.put(&1, :unavailable_uids, unavailable))
        |> Enum.map(&admit_awx_phase_a(&1, owners, holders, actor))
        |> unify_scoped_receivers()
        |> refuse_same_batch_mac_conflicts()

      {entries, redirects} = execute_awx_merges(entries, actor)
      entries = Enum.map(entries, &redirect_awx_entry(&1, redirects))
      record_same_batch_mac_conflicts(contested, entries, redirects)

      live = Enum.filter(entries, &(&1.status == :keep))

      with {:ok, ip_holders} <- load_awx_ip_holders(live) do
        ip_conflicts = find_same_batch_ip_conflicts(live)
        by_index = Map.new(entries, &{&1.index, &1})

        {final_rev, skipped} =
          Enum.reduce(tagged, {[], 0}, fn
            {:other, _index, update}, {acc, skipped} ->
              {[update | acc], skipped}

            {:awx, index, _prepared}, {acc, skipped} ->
              case Map.fetch!(by_index, index) do
                %{status: :skip} -> {acc, skipped + 1}
                entry -> {[finalize_awx_entry(entry, ip_conflicts, ip_holders) | acc], skipped}
              end
          end)

        {:ok, Enum.reverse(final_rev), skipped}
      end
    end
  end

  defp prepare_awx_entry(update, index) do
    metadata = Map.get(update, "metadata") || %{}
    reported_ip = awx_reported_ip(update)

    %{
      index: index,
      update: update,
      partition: Map.get(update, "partition") || "default",
      metadata: metadata,
      scoped_primary: awx_scoped_primary(metadata),
      admissible_macs: admissible_awx_macs(update),
      reported_ip: reported_ip,
      host_name: awx_host_name(update, metadata),
      proxmox_info: HypervisorEnrichmentIngestor.extract_awx_proxmox_info(metadata, reported_ip)
    }
  end

  defp admit_awx_phase_a(entry, owners, holders, actor) do
    owner_uid = Map.get(owners, {entry.partition, entry.scoped_primary})
    entry_holders = awx_entry_holders(entry, holders)
    attachment = resolve_awx_attachment(entry, owner_uid, entry_holders, actor)

    entry
    |> Map.put(:owner_uid, owner_uid)
    |> Map.put(:macs_held?, entry_holders != [])
    |> Map.merge(attachment)
    |> classify_awx_entry()
  end

  defp resolve_awx_attachment(entry, owner_uid, holders, actor) do
    other_holders =
      if owner_uid do
        Enum.reject(holders, &(&1.uid == owner_uid))
      else
        holders
      end

    case other_holders do
      [] ->
        owner_guest =
          if owner_uid do
            holders
            |> Enum.find(&(&1.uid == owner_uid and &1.guest_match?))
            |> case do
              %{guest: guest} -> guest
              _ -> nil
            end
          end

        awx_attachment(owner_uid, false, owner_guest)

      [holder] ->
        claim_type =
          if(holder.guest_match?, do: :managed_child_asset, else: :host_inventory_record)

        claimable? = DeviceClaimPolicy.reusable_for_claim?(holder.device, claim_type)

        cond do
          is_nil(owner_uid) and claimable? ->
            awx_attachment(holder.uid, false, holder.guest)

          is_nil(owner_uid) ->
            awx_attachment(nil, true, nil)

          claimable? and
            SourceAuthorityGuard.ensure_merge_allowed([holder.uid, owner_uid]) == :ok and
              is_nil(MergeEngine.distinct_machines_violation(owner_uid, holder.uid, actor)) ->
            merge = %{
              from: owner_uid,
              to: holder.uid,
              reason:
                if(holder.guest_match?,
                  do: "awx_proxmox_network_match",
                  else: "awx_host_network_match"
                ),
              details: %{
                "awx_integration_id" => entry.scoped_primary,
                "guest_provider_ref" => holder.guest && holder.guest.provider_ref,
                "corroboration" => "mac"
              }
            }

            holder.uid
            |> awx_attachment(false, holder.guest)
            |> Map.put(:proposed_merge, merge)

          true ->
            awx_attachment(owner_uid, true, nil)
        end

      _multiple ->
        first_two = holders |> Enum.map(& &1.uid) |> Enum.uniq() |> Enum.sort() |> Enum.take(2)
        record_ambiguous_mac_owners(first_two, entry.scoped_primary, entry.partition)
        awx_attachment(owner_uid, true, nil)
    end
  end

  defp awx_attachment(receiver_uid, macs_refused?, matched_guest) do
    %{
      receiver_uid: receiver_uid,
      macs_refused?: macs_refused?,
      matched_guest: matched_guest,
      proposed_merge: nil
    }
  end

  # A refused MAC set takes every MAC-based decision with it: the proposed merge, the attachment
  # to a MAC holder and the guest matched by MAC. Only the scoped-primary owner remains.
  defp refuse_awx_macs(entry) do
    entry
    |> Map.merge(awx_attachment(entry.owner_uid, true, nil))
    |> classify_awx_entry()
  end

  defp classify_awx_entry(entry) do
    cond do
      entry.receiver_uid != nil ->
        Map.merge(entry, %{status: :keep, receiver_key: entry.receiver_uid})

      entry.scoped_primary != nil ->
        key =
          entry.scoped_primary
          |> derive_awx_receiver_uid([], entry.partition)
          |> available_receiver_uid(entry.unavailable_uids)

        Map.merge(entry, %{status: :keep, receiver_key: key})

      not entry.macs_refused? and entry.admissible_macs != [] ->
        # Q3: unheld, unrefused admissible MAC without a valid scoped primary seeds
        # a deterministic device (consistent with D6).
        key =
          nil
          |> derive_awx_receiver_uid(entry.admissible_macs, entry.partition)
          |> available_receiver_uid(entry.unavailable_uids)

        Map.merge(entry, %{status: :keep, receiver_key: key})

      true ->
        # Q4/Q5/refused unkeyed: skip and count as :no_identity_evidence.
        Map.merge(entry, %{status: :skip, receiver_key: nil})
    end
  end

  # Observations of one scoped primary in one partition are one host, so they land on one
  # receiver. A refusal of any one of them refuses the MAC sets of all of them. Otherwise, when
  # they disagree, a single MAC-holder attachment is shared by all of them, and failing that
  # every one is refused, leaving the owner or the scoped seed.
  defp unify_scoped_receivers(entries) do
    receivers =
      entries
      |> Enum.filter(&(&1.status == :keep and &1.scoped_primary != nil))
      |> Enum.group_by(&host_key/1)
      |> Enum.flat_map(fn {_key, group} ->
        decision = scoped_group_decision(group)
        Enum.map(group, &{&1.index, decision})
      end)
      |> Map.new()

    Enum.map(entries, fn entry ->
      case Map.get(receivers, entry.index) do
        nil ->
          entry

        :refuse ->
          refuse_awx_macs(entry)

        {:attach, uid} when entry.receiver_uid == uid ->
          entry

        {:attach, uid} ->
          Map.merge(entry, %{receiver_uid: uid, receiver_key: uid, matched_guest: nil})
      end
    end)
  end

  # An observation reporting no admissible MAC, or only MACs no device holds, carries no holder
  # evidence, so only the others choose the MAC-holder attachment; its MACs still count in Q8.
  defp scoped_group_decision(group) do
    receiver_uids =
      group
      |> Enum.filter(& &1.macs_held?)
      |> Enum.map(& &1.receiver_uid)
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()

    cond do
      Enum.any?(group, & &1.macs_refused?) -> :refuse
      match?([_single], group |> Enum.map(& &1.receiver_key) |> Enum.uniq()) -> nil
      match?([_uid], receiver_uids) -> {:attach, hd(receiver_uids)}
      true -> :refuse
    end
  end

  @receiver_reseed_depth 5

  # A derived uid naming a deleted or source-retired row is no eligible receiver: the seed
  # moves along its reseed chain (`Ids.reseeded_device_id/1`) to the first uid without one.
  # `load_unavailable_receivers/1` checks each chain up to its first available uid.
  defp available_receiver_uid(uid, unavailable) do
    uid
    |> Stream.iterate(&Ids.reseeded_device_id/1)
    |> Enum.find(&(not MapSet.member?(unavailable, &1)))
  end

  defp receiver_uid_chain(uid),
    do: uid |> Stream.iterate(&Ids.reseeded_device_id/1) |> Enum.take(@receiver_reseed_depth + 1)

  # A deleted or source-retired row, or a uid merged away whose row is gone: BatchResolver would
  # follow that merge to its survivor, so the uid names no eligible receiver of its own.
  @awx_unavailable_receivers_sql """
  SELECT d.uid
  FROM platform.ocsf_devices d
  WHERE d.uid = ANY($1::text[])
    AND (d.deleted_at IS NOT NULL OR d.source_retired_at IS NOT NULL)
  UNION
  SELECT ma.from_device_id
  FROM platform.merge_audit ma
  WHERE ma.from_device_id = ANY($1::text[])
    AND (ma.reason IS NULL OR ma.reason <> 'unmerge')
    AND NOT EXISTS (SELECT 1 FROM platform.ocsf_devices d WHERE d.uid = ma.from_device_id)
  """

  defp load_unavailable_receivers(entries) do
    entries
    |> Enum.flat_map(fn entry ->
      cond do
        entry.scoped_primary != nil ->
          [derive_awx_receiver_uid(entry.scoped_primary, [], entry.partition)]

        entry.admissible_macs != [] ->
          [derive_awx_receiver_uid(nil, entry.admissible_macs, entry.partition)]

        true ->
          []
      end
    end)
    |> Enum.uniq()
    |> collect_unavailable_receivers(MapSet.new())
  end

  defp collect_unavailable_receivers([], unavailable), do: {:ok, unavailable}

  defp collect_unavailable_receivers(heads, unavailable) do
    chains = Enum.map(heads, &receiver_uid_chain/1)
    candidates = chains |> List.flatten() |> Enum.uniq()

    with {:ok, rows} <- awx_query(@awx_unavailable_receivers_sql, [candidates]) do
      unavailable = MapSet.union(unavailable, MapSet.new(rows, fn [uid] -> uid end))

      chains
      |> Enum.filter(&Enum.all?(&1, fn uid -> MapSet.member?(unavailable, uid) end))
      |> Enum.map(&Ids.reseeded_device_id(List.last(&1)))
      |> collect_unavailable_receivers(unavailable)
    end
  end

  defp derive_awx_receiver_uid(scoped_primary, macs, partition) do
    Ids.generate_deterministic_device_id(%{
      integration_id: scoped_primary,
      mac: List.first(macs),
      macs: macs,
      partition: partition
    })
  end

  # Q8: if two or more distinct receivers in one partition claim the same previously unseen
  # admissible MAC in one batch, refuse the full MAC set on every competing observation, and on
  # every observation of a competing scoped host, so the host stays on one receiver. Returns the
  # entries and the contested MACs with their claimants.
  defp refuse_same_batch_mac_conflicts(entries) do
    contested =
      entries
      |> Enum.filter(&(&1.status == :keep and not &1.macs_refused?))
      |> Enum.flat_map(fn entry ->
        Enum.map(entry.admissible_macs, &{{entry.partition, &1}, entry})
      end)
      |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
      |> Enum.filter(fn {_key, claimants} ->
        claimants |> Enum.map(& &1.receiver_key) |> Enum.uniq() |> length() > 1
      end)
      |> Enum.sort()

    competing = for {_key, claimants} <- contested, entry <- claimants, do: entry
    refused = MapSet.new(competing, & &1.index)

    refused_hosts =
      for entry <- competing, entry.scoped_primary, into: MapSet.new(), do: host_key(entry)

    entries =
      Enum.map(entries, fn entry ->
        if MapSet.member?(refused, entry.index) or
             (entry.scoped_primary != nil and MapSet.member?(refused_hosts, host_key(entry))),
           do: refuse_awx_macs(entry),
           else: entry
      end)

    {entries, contested}
  end

  # The Q8 decision names each competing observation's receiver as it stands once the batch's
  # merges have run, or the receiver it claimed when the refusal leaves it without one. When the
  # refusal lands every claimant on one receiver, it names the receivers they competed as, their
  # survivors while two remain distinct, else the receivers as they were claimed.
  defp record_same_batch_mac_conflicts(contested, entries, redirects) do
    by_index = Map.new(entries, &{&1.index, &1})

    Enum.each(contested, fn {{partition, mac}, claimants} ->
      claimed = Enum.map(claimants, &merged_uid(&1.receiver_key, redirects))

      landed =
        claimants
        |> Enum.zip(claimed)
        |> Enum.map(fn {claimant, claimed_uid} ->
          Map.fetch!(by_index, claimant.index).receiver_key || claimed_uid
        end)
        |> Enum.uniq()

      named =
        Enum.find(
          [landed, Enum.uniq(claimed), claimants |> Enum.map(& &1.receiver_key) |> Enum.uniq()],
          landed,
          &match?([_, _ | _], &1)
        )

      named |> Enum.sort() |> Enum.take(2) |> record_ambiguous_mac_owners(nil, partition, mac)
    end)
  end

  # A receiver the batch merged away lands on its survivor, following chained merges.
  defp redirect_awx_entry(entry, redirects) do
    %{
      entry
      | owner_uid: merged_uid(entry.owner_uid, redirects),
        receiver_uid: merged_uid(entry.receiver_uid, redirects),
        receiver_key: merged_uid(entry.receiver_key, redirects)
    }
  end

  defp merged_uid(uid, redirects) do
    case Map.fetch(redirects, uid) do
      {:ok, to} -> merged_uid(to, redirects)
      :error -> uid
    end
  end

  defp host_key(entry), do: {entry.partition, entry.scoped_primary}

  # A vetoed merge refuses the MAC sets of every observation of its scoped host, so none of
  # them stays attached to the refused holder.
  defp execute_awx_merges(entries, actor) do
    {entries, {merged, vetoed}} =
      Enum.map_reduce(entries, {MapSet.new(), MapSet.new()}, fn
        %{proposed_merge: %{from: from, to: to} = merge} = entry, {merged, vetoed} ->
          cond do
            MapSet.member?(vetoed, veto_key(entry)) ->
              {entry, {merged, vetoed}}

            MapSet.member?(merged, {from, to}) ->
              {%{entry | proposed_merge: nil}, {merged, vetoed}}

            true ->
              merge_opts = [actor: actor, reason: merge.reason, details: merge.details]

              case IdentityReconciler.merge_devices(from, to, merge_opts) do
                :ok ->
                  {%{entry | proposed_merge: nil}, {MapSet.put(merged, {from, to}), vetoed}}

                _vetoed ->
                  {entry, {merged, MapSet.put(vetoed, veto_key(entry))}}
              end
          end

        entry, acc ->
          {entry, acc}
      end)

    entries =
      Enum.map(entries, fn entry ->
        if MapSet.member?(vetoed, veto_key(entry)), do: refuse_awx_macs(entry), else: entry
      end)

    {entries, Map.new(merged)}
  end

  defp veto_key(%{scoped_primary: nil, index: index}), do: {:observation, index}
  defp veto_key(entry), do: host_key(entry)

  defp find_same_batch_ip_conflicts(entries) do
    entries
    |> Enum.flat_map(fn entry ->
      case awx_candidate_ip(entry) do
        {ip, _kind} -> [{{entry.partition, ip_key(ip)}, entry.receiver_key}]
        nil -> []
      end
    end)
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Enum.reduce(%{}, fn {key, receivers}, acc ->
      distinct = receivers |> Enum.uniq() |> Enum.sort()
      if length(distinct) > 1, do: Map.put(acc, key, distinct), else: acc
    end)
  end

  defp finalize_awx_entry(entry, ip_conflicts, ip_holders) do
    {update, metadata} = apply_awx_mac_decision(entry.update, entry.metadata, entry)

    metadata =
      if entry.scoped_primary, do: metadata, else: strip_unscoped_awx_identity(metadata)

    update =
      if entry.receiver_uid do
        Map.put(update, "device_id", entry.receiver_uid)
      else
        Map.delete(update, "device_id")
      end

    update = Map.put(update, :awx_admitted_uid, entry.receiver_key)

    {update, metadata} = apply_awx_ip_decision(update, metadata, entry, ip_conflicts, ip_holders)
    Map.put(update, "metadata", metadata)
  end

  # Without a valid scoped primary an AWX observation is admitted on its MACs alone, so an
  # integration id it carries (a malformed `awx:v2:` value, say) is no identity evidence.
  defp strip_unscoped_awx_identity(metadata) do
    Map.drop(metadata, [
      "integration_id",
      "integrationId",
      "legacy_integration_ids",
      "legacyIntegrationIds"
    ])
  end

  defp apply_awx_mac_decision(update, metadata, entry) do
    metadata =
      Map.reject(metadata, fn {k, _v} -> is_binary(k) and String.starts_with?(k, "alt_mac:") end)

    if entry.macs_refused? or entry.admissible_macs == [] do
      {Map.put(update, "mac", nil), retain_awx_mac_evidence(metadata, MapSet.new())}
    else
      kept = retain_awx_mac_evidence(metadata, MapSet.new(entry.admissible_macs))

      {Map.put(update, "mac", List.first(entry.admissible_macs)),
       Map.put(kept, "mac_addresses", entry.admissible_macs)}
    end
  end

  # Every copy of the observation's MACs keeps only the admitted ones: the metadata root, the
  # AWX block and its membership entries all carry them, and a later guest sync reads them as
  # hardware evidence.
  defp retain_awx_mac_evidence(metadata, admitted) do
    metadata = retain_admitted_macs(metadata, admitted)

    metadata =
      case Map.get(metadata, "awx") do
        awx when is_map(awx) -> Map.put(metadata, "awx", retain_admitted_macs(awx, admitted))
        _ -> metadata
      end

    case Map.get(metadata, "awx_memberships") do
      memberships when is_map(memberships) ->
        retained =
          Map.new(memberships, fn
            {key, entry} when is_map(entry) -> {key, retain_admitted_macs(entry, admitted)}
            other -> other
          end)

        Map.put(metadata, "awx_memberships", retained)

      _ ->
        metadata
    end
  end

  defp retain_admitted_macs(map, admitted) do
    Enum.reduce(map, %{}, fn {key, value}, acc ->
      name = to_string(key)

      cond do
        name == "mac_addresses" ->
          case admitted_atomic_macs(value, admitted) do
            [] -> acc
            kept -> Map.put(acc, key, kept)
          end

        name == "proxmox_hwaddr" ->
          case admitted_atomic_macs(value, admitted) do
            [] -> acc
            kept -> Map.put(acc, key, Enum.join(kept, ","))
          end

        String.starts_with?(name, "proxmox_net") ->
          if Enum.all?(mac_texts(value), &admitted_mac?(&1, admitted)),
            do: Map.put(acc, key, value),
            else: acc

        true ->
          Map.put(acc, key, value)
      end
    end)
  end

  defp admitted_atomic_macs(value, admitted),
    do: value |> atomic_macs() |> Enum.filter(&admitted_mac?(&1, admitted))

  defp atomic_macs(value) when is_binary(value), do: String.split(value, ~r/[\s,;]+/, trim: true)
  defp atomic_macs(value) when is_list(value), do: Enum.flat_map(value, &atomic_macs/1)
  defp atomic_macs(_value), do: []

  defp admitted_mac?(value, admitted) when is_binary(value) do
    macs = SourceCorroboration.hardware_macs([value])
    MapSet.size(macs) > 0 and MapSet.subset?(macs, admitted)
  end

  defp admitted_mac?(_value, _admitted), do: false

  defp mac_texts(value) when is_binary(value),
    do: ~r/(?:[0-9A-Fa-f]{2}[:-]){5}[0-9A-Fa-f]{2}/ |> Regex.scan(value) |> List.flatten()

  defp mac_texts(value) when is_map(value), do: value |> Map.values() |> mac_texts()
  defp mac_texts(value) when is_list(value), do: Enum.flat_map(value, &mac_texts/1)
  defp mac_texts(_value), do: []

  defp apply_awx_ip_decision(update, metadata, entry, ip_conflicts, ip_holders) do
    case awx_candidate_ip(entry) do
      nil ->
        {Map.put(update, "ip", nil), metadata}

      {candidate_ip, ip_kind} ->
        slot = {entry.partition, ip_key(candidate_ip)}
        others = ip_holders |> Map.get(slot, []) |> Enum.reject(&(&1.uid == entry.receiver_key))
        holder = Enum.find(others, List.first(others), &is_nil(&1.source_retired_at))
        batch_claimants = Map.get(ip_conflicts, slot, [])
        db_conflict? = holder != nil
        batch_conflict? = length(batch_claimants) > 1

        if db_conflict? or batch_conflict? do
          existing_uid =
            if db_conflict? do
              holder.uid
            else
              Enum.find(batch_claimants, &(&1 != entry.receiver_key))
            end

          reviewed =
            Enum.find(others, fn other ->
              is_nil(other.source_retired_at) and
                host_labels_agree?(entry.host_name, other.hostname)
            end)

          if ip_kind == :awx_reported and reviewed do
            record_awx_hostname_review(entry, reviewed, candidate_ip)
          end

          refused_claim =
            build_awx_refused_claim(entry, existing_uid, candidate_ip, ip_kind)

          metadata = Normalize.strip_ip_alias_inputs(metadata, candidate_ip)

          update =
            update
            |> Map.put("ip", nil)
            |> Map.put(:awx_refused_address_claims, [refused_claim])

          {update, metadata}
        else
          update = Map.put(update, "ip", candidate_ip)

          update =
            if ip_kind == :guest_inferred do
              update
              |> Map.put(:ip_source_override, "proxmox_guest")
              |> Map.put(:address_claim_source, %{
                source_type: "proxmox_guest",
                source_identifier_type: :integration_id,
                source_identifier_value: entry.matched_guest.provider_ref
              })
            else
              update
            end

          {update, metadata}
        end
    end
  end

  defp awx_candidate_ip(entry) do
    cond do
      present?(entry.reported_ip) ->
        {entry.reported_ip, :awx_reported}

      entry.matched_guest != nil ->
        case entry.matched_guest.address do
          ip when is_binary(ip) and ip != "" -> {ip, :guest_inferred}
          _ -> nil
        end

      true ->
        nil
    end
  end

  defp build_awx_refused_claim(entry, existing_uid, ip, ip_kind) do
    {source_type, id_type, id_value} =
      case ip_kind do
        :guest_inferred ->
          {"proxmox_guest", :integration_id,
           entry.matched_guest && entry.matched_guest.provider_ref}

        :awx_reported ->
          if entry.scoped_primary do
            {"awx", :integration_id, entry.scoped_primary}
          else
            {"awx", :mac, List.first(entry.admissible_macs)}
          end
      end

    %{
      ip: ip,
      existing_device_uid: existing_uid,
      mac: if(entry.macs_refused?, do: nil, else: List.first(entry.admissible_macs)),
      source_type: source_type,
      source_id: string_value(entry.metadata, ["sync_service_id"]),
      source_identifier_type: id_type,
      source_identifier_value: id_value,
      metadata:
        Map.take(entry.metadata, [
          "sync_service_id",
          "site",
          "Site",
          "site_code",
          "site_name",
          "location"
        ])
    }
  end

  defp record_awx_hostname_review(entry, holder, ip) do
    DecisionLog.record(
      :policy_block,
      "hostname_agreement_not_identity",
      [entry.receiver_key, holder.uid],
      subject: ip,
      source: "awx_host_name",
      evidence: %{
        "incoming_device_uid" => entry.receiver_key,
        "existing_device_uid" => holder.uid,
        "hostname" => holder.hostname,
        "awx_host_name" => entry.host_name,
        "ip" => ip,
        "partition" => entry.partition
      }
    )
  end

  defp record_ambiguous_mac_owners(first_two, scoped_primary, partition, contested_mac \\ nil) do
    Logger.warning(
      "DeviceDiscoveryIngestor: ambiguous_awx_mac_owners in partition #{partition}: " <>
        "#{inspect(first_two)}"
    )

    evidence =
      %{
        "holder_uids" => first_two,
        "partition" => partition
      }
      |> maybe_put("awx_integration_id", scoped_primary)
      |> maybe_put("mac", contested_mac)

    DecisionLog.record(
      :policy_block,
      "ambiguous_awx_mac_owners",
      first_two,
      subject: contested_mac || scoped_primary,
      source: "awx_mac_admission",
      evidence: evidence
    )
  end

  defp awx_scoped_primary(metadata) when is_map(metadata) do
    value = Map.get(metadata, "integration_id") || Map.get(metadata, :integration_id)

    if is_binary(value) and IntegrationIdentity.awx_v2_id?(value) do
      String.trim(value)
    end
  end

  defp awx_scoped_primary(_metadata), do: nil

  defp admissible_awx_macs(update) when is_map(update) do
    metadata = Map.get(update, "metadata") || %{}

    alt_macs =
      for {k, _v} <- metadata,
          is_binary(k),
          String.starts_with?(k, "alt_mac:"),
          do: String.trim_leading(k, "alt_mac:")

    [Map.get(update, "mac") | List.wrap(Map.get(metadata, "mac_addresses")) ++ alt_macs]
    |> SourceCorroboration.hardware_macs()
    |> Enum.sort()
  end

  defp awx_reported_ip(update) do
    ip = Map.get(update, "ip")
    if is_binary(ip) and valid_ip?(ip), do: String.trim(ip)
  end

  defp awx_host_name(update, metadata) do
    first_present([
      Map.get(update, "hostname"),
      get_in(metadata, ["awx", "host_name"])
    ])
  end

  # Controller-scoped AWX ids identify at most one eligible device in the partition.
  # Ambiguous (2+) or retired/deleted owners yield no owner rather than picking by last_seen.
  @awx_scoped_owner_sql """
  SELECT ranked.identifier_value, ranked.device_id
  FROM (
    SELECT owners.identifier_value,
           owners.device_id,
           ROW_NUMBER() OVER (
             PARTITION BY owners.identifier_value ORDER BY owners.device_id
           ) AS rn
    FROM (
      SELECT DISTINCT di.identifier_value, di.device_id
      FROM platform.device_identifiers di
      JOIN platform.ocsf_devices d
        ON d.uid = di.device_id
       AND d.deleted_at IS NULL
       AND d.source_retired_at IS NULL
       AND d.partition = $2
      WHERE di.identifier_type = 'integration_id'
        AND di.identifier_value = ANY($1::text[])
        AND COALESCE(di.partition, 'default') = $2
    ) owners
  ) ranked
  WHERE ranked.rn <= 2
  """

  # Eligible devices in the partition holding any of the admissible MACs ($1) in
  # ocsf_devices.mac or a MAC identifier row, with the MACs each one holds.
  @awx_direct_mac_holders_sql """
  WITH matched AS (
    SELECT m.uid, held.mac
    FROM platform.ocsf_devices m
    CROSS JOIN LATERAL unnest(
      regexp_split_to_array(upper(translate(m.mac, ':-.', '')), '[,;[:space:]]+')
    ) AS held(mac)
    WHERE m.partition = $2
      AND m.deleted_at IS NULL
      AND m.source_retired_at IS NULL
      AND m.mac IS NOT NULL
      AND regexp_split_to_array(upper(translate(m.mac, ':-.', '')), '[,;[:space:]]+')
          && CAST($1 AS text[])
    UNION
    SELECT di.device_id, di.identifier_value
    FROM platform.device_identifiers di
    WHERE di.identifier_type = 'mac'
      AND COALESCE(di.partition, 'default') = $2
      AND di.identifier_value = ANY($1::text[])
  )
  SELECT d.uid,
         d.agent_id,
         COALESCE(d.discovery_sources, ARRAY[]::text[]),
         COALESCE(d.metadata, '{}'::jsonb),
         array_agg(DISTINCT matched.mac)
  FROM matched
  JOIN platform.ocsf_devices d
    ON d.uid = matched.uid
   AND d.deleted_at IS NULL
   AND d.source_retired_at IS NULL
   AND d.partition = $2
  WHERE matched.mac = ANY($1::text[])
  GROUP BY d.uid, d.agent_id, d.discovery_sources, d.metadata
  ORDER BY d.uid
  """

  # Eligible devices in the partition bound to a Proxmox guest with one of the VMIDs ($1).
  @awx_guest_mac_holders_sql """
  SELECT d.uid,
         d.agent_id,
         COALESCE(d.discovery_sources, ARRAY[]::text[]),
         COALESCE(d.metadata, '{}'::jsonb),
         g.provider_ref,
         g.vmid,
         COALESCE(g.metadata->>'node', h.name) AS node_name,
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
           (SELECT jsonb_agg(
                     jsonb_build_object(
                       'name', n.name,
                       'source', n.source,
                       'metadata', COALESCE(n.metadata, '{}'::jsonb),
                       'ip_addresses', to_jsonb(COALESCE(n.ip_addresses, ARRAY[]::text[])),
                       'cidr', n.cidr,
                       'address', n.address
                     )
                     ORDER BY n.id
                   )
            FROM platform.virtualization_network_interfaces n
            WHERE n.guest_id = g.id),
           '[]'::jsonb
         ) AS interfaces
  FROM platform.virtualization_guests g
  LEFT JOIN platform.virtualization_hosts h ON h.id = g.host_id
  JOIN platform.ocsf_devices d
    ON d.uid = g.device_uid
   AND d.deleted_at IS NULL
   AND d.source_retired_at IS NULL
   AND d.partition = $2
  WHERE g.provider = 'proxmox'
    AND g.vmid = ANY($1)
  ORDER BY d.uid
  """

  # Any non-deleted row in the partition occupies the active-IP slot (including source-retired
  # rows). The holders stored under one of the spellings $1, by the active-IP index.
  @awx_ip_holders_sql """
  SELECT d.ip, d.uid, d.hostname, d.source_retired_at
  FROM platform.ocsf_devices d
  WHERE d.deleted_at IS NULL
    AND d.partition = $2
    AND d.ip = ANY($1::text[])
  """

  # The holders of an IPv6 address $1 under any other spelling, zone or prefix length included.
  @awx_ipv6_holders_sql """
  SELECT d.ip, d.uid, d.hostname, d.source_retired_at
  FROM platform.ocsf_devices d
  WHERE d.deleted_at IS NULL
    AND d.partition = $2
    AND d.ip LIKE '%:%'
    AND (CASE WHEN pg_input_is_valid(split_part(split_part(btrim(d.ip), '%', 1), '/', 1), 'inet')
              THEN split_part(split_part(btrim(d.ip), '%', 1), '/', 1)::inet END)
      = ANY(CAST($1 AS text[])::inet[])
  """

  defp load_awx_scoped_owners(entries) do
    entries
    |> Enum.filter(& &1.scoped_primary)
    |> Enum.group_by(& &1.partition, & &1.scoped_primary)
    |> reduce_ok(%{}, fn {partition, primaries}, acc ->
      with {:ok, rows} <- awx_query(@awx_scoped_owner_sql, [Enum.uniq(primaries), partition]) do
        owners =
          rows
          |> Enum.group_by(fn [value, _uid] -> value end, fn [_value, uid] -> uid end)
          |> Enum.flat_map(fn {value, uids} ->
            case Enum.uniq(uids) do
              [uid] -> [{{partition, value}, uid}]
              _ambiguous -> []
            end
          end)

        {:ok, Map.merge(acc, Map.new(owners))}
      end
    end)
  end

  # Holders of admissible MACs across:
  #   1. ocsf_devices.mac
  #   2. platform.device_identifiers (type = 'mac')
  #   3. matching Proxmox guest NICs (positive VMID, compatible node when both known, non-lo NIC)
  defp load_awx_mac_holders(entries) do
    with_macs = Enum.filter(entries, &(&1.admissible_macs != []))

    with {:ok, direct} <- load_direct_mac_holders(with_macs),
         {:ok, guests} <- load_guest_rows(with_macs) do
      {:ok, %{direct: direct, guests: guests}}
    end
  end

  defp load_direct_mac_holders(entries) do
    entries
    |> Enum.group_by(& &1.partition, & &1.admissible_macs)
    |> reduce_ok(%{}, fn {partition, mac_lists}, acc ->
      macs = mac_lists |> List.flatten() |> Enum.uniq()

      with {:ok, rows} <- awx_query(@awx_direct_mac_holders_sql, [macs, partition]) do
        by_mac =
          rows
          |> Enum.flat_map(fn [uid, agent_id, discovery_sources, metadata, held_macs] ->
            holder = %{
              uid: uid,
              guest_match?: false,
              guest: nil,
              device: holder_device(uid, agent_id, discovery_sources, metadata)
            }

            held_macs |> List.wrap() |> Enum.uniq() |> Enum.map(&{&1, holder})
          end)
          |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))

        {:ok, Map.put(acc, partition, by_mac)}
      end
    end)
  end

  defp load_guest_rows(entries) do
    entries
    |> Enum.flat_map(fn
      %{proxmox_info: %{vmid: vmid}} = entry when is_integer(vmid) and vmid > 0 ->
        [{entry.partition, vmid}]

      _entry ->
        []
    end)
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> reduce_ok(%{}, fn {partition, vmids}, acc ->
      with {:ok, rows} <- awx_query(@awx_guest_mac_holders_sql, [Enum.uniq(vmids), partition]) do
        by_vmid =
          rows
          |> Enum.map(fn [
                           uid,
                           agent_id,
                           discovery_sources,
                           metadata,
                           provider_ref,
                           vmid,
                           node_name,
                           nic_macs,
                           interfaces
                         ] ->
            %{
              uid: uid,
              device: holder_device(uid, agent_id, discovery_sources, metadata),
              provider_ref: provider_ref,
              vmid: vmid,
              node: node_name,
              hw_macs: SourceCorroboration.hardware_macs(nic_macs),
              address: GuestAddress.primary(List.wrap(interfaces))
            }
          end)
          |> Enum.group_by(& &1.vmid)

        {:ok, Map.put(acc, partition, by_vmid)}
      end
    end)
  end

  defp holder_device(uid, agent_id, discovery_sources, metadata) do
    %Device{
      uid: uid,
      agent_id: agent_id,
      discovery_sources: List.wrap(discovery_sources),
      metadata: metadata || %{}
    }
  end

  # All eligible devices in the entry's partition holding any of its admissible MACs. When one
  # device matches both as a guest NIC and directly, the guest match takes precedence.
  defp awx_entry_holders(%{admissible_macs: []}, _holders), do: []

  defp awx_entry_holders(entry, holders) do
    awx_mac_set = MapSet.new(entry.admissible_macs)
    direct_by_mac = Map.get(holders.direct, entry.partition, %{})

    direct = Enum.flat_map(entry.admissible_macs, &Map.get(direct_by_mac, &1, []))

    guests =
      holders.guests
      |> Map.get(entry.partition, %{})
      |> Map.get(entry.proxmox_info && entry.proxmox_info[:vmid], [])
      |> Enum.filter(&guest_matches?(&1, entry.proxmox_info, awx_mac_set))
      |> Enum.map(fn guest ->
        %{
          uid: guest.uid,
          guest_match?: true,
          guest: %{
            provider_ref: guest.provider_ref,
            vmid: guest.vmid,
            node: guest.node,
            address: guest.address
          },
          device: guest.device
        }
      end)

    direct
    |> Map.new(&{&1.uid, &1})
    |> Map.merge(Map.new(guests, &{&1.uid, &1}))
    |> Map.values()
    |> Enum.sort_by(& &1.uid)
  end

  defp guest_matches?(guest, %{vmid: vmid} = info, awx_mac_set)
       when is_integer(vmid) and vmid > 0 do
    compatible_node? =
      is_nil(info.node) or is_nil(guest.node) or
        String.downcase(to_string(info.node)) == String.downcase(to_string(guest.node))

    guest.vmid == vmid and compatible_node? and
      not MapSet.disjoint?(awx_mac_set, guest.hw_macs)
  end

  defp guest_matches?(_guest, _info, _awx_mac_set), do: false

  defp load_awx_ip_holders(entries) do
    entries
    |> Enum.flat_map(fn entry ->
      case awx_candidate_ip(entry) do
        {ip, _kind} -> [{entry.partition, ip}]
        nil -> []
      end
    end)
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> reduce_ok(%{}, fn {partition, ips}, acc ->
      values = ips |> Enum.flat_map(&Address.inet_values/1) |> Enum.uniq()
      ipv6? = Enum.any?(ips, &String.contains?(&1, ":"))

      with {:ok, exact} <- awx_query(@awx_ip_holders_sql, [Enum.uniq(ips ++ values), partition]),
           {:ok, canonical} <- load_awx_ipv6_holders(ipv6?, values, partition) do
        holders =
          (exact ++ canonical)
          |> Enum.uniq_by(fn [_ip, uid, _hostname, _retired_at] -> uid end)
          |> Enum.sort_by(fn [_ip, uid, _hostname, _retired_at] -> uid end)
          |> Enum.group_by(
            fn [ip, _uid, _hostname, _retired_at] -> {partition, ip_key(ip)} end,
            fn [_ip, uid, hostname, retired_at] ->
              %{uid: uid, hostname: hostname, source_retired_at: retired_at}
            end
          )

        {:ok, Map.merge(acc, holders)}
      end
    end)
  end

  defp load_awx_ipv6_holders(false, _values, _partition), do: {:ok, []}

  defp load_awx_ipv6_holders(true, values, partition),
    do: awx_query(@awx_ipv6_holders_sql, [values, partition])

  # One address however it is spelled (`Address.key/1`).
  defp ip_key(ip), do: Address.key(ip) || String.trim(ip)

  defp awx_query(sql, params) do
    case Repo.query(sql, params) do
      {:ok, %{rows: rows}} -> {:ok, rows}
      {:error, reason} -> {:error, {:awx_admission_lookup_failed, reason}}
    end
  end

  defp reduce_ok(enumerable, acc, fun) do
    Enum.reduce_while(enumerable, {:ok, acc}, fn item, {:ok, acc} ->
      case fun.(item, acc) do
        {:ok, acc} -> {:cont, {:ok, acc}}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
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
