defmodule ServiceRadarWebNG.Devices.ManualDeviceCreator do
  @moduledoc """
  Creates inventory devices from manual entry and bulk imports.
  See `upsert/2` for how imports merge with existing inventory.
  """

  alias Ash.Error.Changes.InvalidAttribute
  alias Ash.Error.Invalid
  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Ash.NotificationQueue
  alias ServiceRadar.Ash.Page
  alias ServiceRadar.Camera.Lifecycle, as: CameraLifecycle
  alias ServiceRadar.Inventory.Device
  alias ServiceRadar.Inventory.DeviceIdentifier
  alias ServiceRadar.Inventory.DevicePubSub
  alias ServiceRadar.Inventory.Identity.DecisionLog
  alias ServiceRadar.Inventory.Identity.Fence
  alias ServiceRadar.Inventory.IdentityReconciler
  alias ServiceRadar.Repo
  alias ServiceRadarWebNG.Devices.HostnameResolver

  require Ash.Query
  require Logger

  @partition_slug ~r/^[a-z0-9][a-z0-9_-]{0,62}$/

  @doc false
  def parse_partition(nil), do: {:ok, ""}

  def parse_partition(value) when is_binary(value) do
    case value |> String.trim() |> String.downcase() do
      "" ->
        {:ok, ""}

      slug ->
        if Regex.match?(@partition_slug, slug) do
          {:ok, slug}
        else
          {:error, slug}
        end
    end
  end

  def parse_partition(_value), do: {:error, "invalid"}

  @doc false
  def coerce_partition(value) do
    case parse_partition(value) do
      {:ok, ""} -> "default"
      {:ok, slug} -> slug
      {:error, _} -> "default"
    end
  end

  @type hostname_collision ::
          {:hostname_collision, %{hostname: String.t(), partition: String.t(), count: pos_integer()}}

  @spec create(map() | nil, map()) ::
          {:ok, struct()} | {:ok, struct(), hostname_collision()} | {:error, term()}
  def create(nil, _device_data), do: {:error, :missing_scope}

  def create(scope, device_data) when is_map(device_data) do
    case upsert(scope, device_data) do
      {:ok, _kind, device} -> {:ok, device}
      {:ok, _kind, device, collision} -> {:ok, device, collision}
      {:error, _} = error -> error
    end
  end

  @doc """
  Creates a device, or merges spreadsheet fields onto a matching inventory row.

  A match is the deterministic manual UID, the primary IP, or an IP identifier.
  Hostname matches never update, restore, or merge an existing device: after
  writing, if one live device in the partition (or, when none is live, one
  non-merged soft-deleted device) shares the hostname, a `hostname_agreement_not_identity`
  decision is recorded for operator review; if multiple live devices share it,
  no decision is recorded and a hostname collision notice with the count is
  returned as a fourth element. Tags and metadata merge. A supplied name takes
  precedence over the hostname, and a nonblank zone replaces the existing zone.
  IP, MAC, vendor name and model only fill gaps. A known type replaces the
  current type while an unknown value such as `kiosk` only fills a blank type.
  """
  @spec upsert(map() | nil, map()) ::
          {:ok, :created | :updated, struct()}
          | {:ok, :created | :updated, struct(), hostname_collision()}
          | {:error, term()}
  def upsert(nil, _device_data), do: {:error, :missing_scope}

  def upsert(scope, device_data) when is_map(device_data) do
    with {:ok, device_data} <- prepare_device_data(device_data) do
      uid = generate_device_uid(device_data.ip, device_data.partition)
      attrs = build_device_attrs(uid, device_data)

      scope
      |> find_existing_matches(uid, device_data)
      |> persist_upsert(attrs, device_data, scope)
    end
  end

  @doc false
  @spec resolve_hostname(String.t()) :: {:ok, String.t()} | {:error, term()}
  def resolve_hostname(hostname), do: hostname_resolver().resolve(hostname)

  defp prepare_device_data(device_data) do
    device_data =
      device_data
      |> normalize_device_data()
      |> resolve_hostname_ip()

    case device_data do
      {:error, reason} -> {:error, reason}
      data -> {:ok, data}
    end
  end

  defp normalize_device_data(device_data) do
    raw_partition = Map.get(device_data, :partition) || Map.get(device_data, "partition")

    case parse_partition(raw_partition) do
      {:ok, partition} ->
        %{
          name: blank_to_nil(Map.get(device_data, :name) || Map.get(device_data, "name")),
          hostname: blank_to_nil(Map.get(device_data, :hostname) || Map.get(device_data, "hostname")),
          ip: blank_to_nil(Map.get(device_data, :ip) || Map.get(device_data, "ip")),
          mac: normalize_mac(Map.get(device_data, :mac) || Map.get(device_data, "mac")),
          vendor_name: blank_to_nil(Map.get(device_data, :vendor_name) || Map.get(device_data, "vendor_name")),
          model: blank_to_nil(Map.get(device_data, :model) || Map.get(device_data, "model")),
          zone: blank_to_nil(Map.get(device_data, :zone) || Map.get(device_data, "zone")),
          partition: if(partition == "", do: "default", else: partition),
          type: blank_to_nil(Map.get(device_data, :type) || Map.get(device_data, "type")),
          tags: Map.get(device_data, :tags) || Map.get(device_data, "tags") || [],
          metadata: stringify_metadata(Map.get(device_data, :metadata) || Map.get(device_data, "metadata") || %{})
        }

      {:error, slug} ->
        {:error, {:invalid_partition, slug}}
    end
  end

  defp resolve_hostname_ip({:error, _} = error), do: error

  defp resolve_hostname_ip(%{ip: ip} = device_data) when is_binary(ip), do: device_data

  defp resolve_hostname_ip(%{hostname: nil}), do: {:error, :missing_device_address}

  defp resolve_hostname_ip(%{hostname: hostname} = device_data) when is_binary(hostname) do
    case resolve_hostname(hostname) do
      {:ok, ip} -> %{device_data | ip: ip}
      {:error, reason} -> {:error, {:hostname_resolution_failed, hostname, reason}}
    end
  end

  defp resolve_hostname_ip(device_data), do: device_data

  defp build_device_attrs(uid, device_data) do
    now = DateTime.utc_now()

    %{
      uid: uid,
      hostname: device_data.hostname,
      ip: device_data.ip,
      mac: device_data.mac,
      vendor_name: device_data.vendor_name,
      model: device_data.model,
      zone: device_data.zone,
      partition: device_data.partition,
      name: device_data.name,
      type: device_data.type,
      type_id: parse_type_id(device_data.type),
      is_managed: true,
      is_active: true,
      tags: normalize_tags(device_data.tags),
      metadata: Map.put(device_data.metadata, "type_manually_set", meaningful_type?(device_data.type)),
      discovery_sources: ["manual"],
      first_seen_time: now,
      last_seen_time: now,
      created_time: now
    }
    |> Enum.reject(fn
      {_key, nil} -> true
      {_key, ""} -> true
      {:metadata, metadata} when metadata == %{} -> true
      _ -> false
    end)
    |> Map.new()
  end

  defp persist_upsert({:ok, []}, attrs, device_data, scope) do
    case create_new_device(attrs, scope) do
      {:ok, device} ->
        finalize_upsert(:created, device, device_data)

      {:error, %Invalid{} = error} ->
        if unique_uid_error?(error) or unique_ip_error?(error) do
          retry_unique_uid_as_update(attrs, device_data, scope, error)
        else
          {:error, error}
        end

      {:error, _} = error ->
        error
    end
  end

  defp persist_upsert({:ok, matches}, attrs, device_data, scope) do
    canonical = select_canonical_match(matches)
    duplicates = duplicate_matches(matches, canonical)
    update_matched_device(canonical.device, duplicates, attrs, device_data, scope)
  end

  defp persist_upsert({:error, _} = error, _attrs, _device_data, _scope), do: error

  defp retry_unique_uid_as_update(attrs, device_data, scope, error) do
    with {:ok, []} <- lookup_by_uid(scope, Map.get(attrs, :uid)),
         {:ok, []} <- lookup_by_ip(scope, device_data.ip, device_data.partition) do
      {:error, error}
    else
      {:ok, [device | _]} ->
        update_matched_device(device, [], attrs, device_data, scope)

      {:error, _} = lookup_error ->
        lookup_error
    end
  end

  defp update_matched_device(device, duplicates, attrs, device_data, scope) do
    with {:ok, restored} <- resolve_live_target(device, scope),
         {:ok, updated} <- update_existing_device(restored, attrs, scope),
         {:ok, updated} <- maybe_merge_metadata(updated, device_data, scope),
         :ok <- merge_active_duplicates(duplicates, updated) do
      case get_reconciled_device(updated.uid, scope) do
        {:ok, reconciled} -> finalize_upsert(:updated, reconciled, device_data)
        {:error, _} = error -> error
      end
    end
  end

  defp finalize_upsert(kind, device, device_data) do
    case review_hostname_collisions(device, device_data) do
      {:hostname_collision, _} = collision -> {:ok, kind, device, collision}
      :ok -> {:ok, kind, device}
    end
  end

  # After writing by non-name evidence, inspect other devices in the same
  # partition that carry the submitted hostname. One live match, or one
  # non-merged soft-deleted match when no live device carries the hostname, opens
  # a D1 review decision without touching the matched row. Several live matches
  # open no task and surface a collision notice with the count.
  defp review_hostname_collisions(device, device_data) do
    case blank_to_nil(device_data.hostname) do
      nil ->
        :ok

      hostname ->
        partition = device.partition || device_data.partition
        submitted_ip = blank_to_nil(device_data.ip)
        check_hostname_candidates(device.uid, partition, hostname, submitted_ip)
    end
  end

  defp check_hostname_candidates(written_uid, partition, hostname, submitted_ip) do
    case Repo.query(
           """
           SELECT
             COUNT(*) FILTER (WHERE deleted_at IS NULL) AS live_count,
             MIN(uid) FILTER (WHERE deleted_at IS NULL) AS live_uid,
             COUNT(*) FILTER (WHERE deleted_at IS NOT NULL AND COALESCE(deleted_reason, '') <> 'merged') AS deleted_count,
             MIN(uid) FILTER (WHERE deleted_at IS NOT NULL AND COALESCE(deleted_reason, '') <> 'merged') AS deleted_uid
           FROM platform.ocsf_devices
           WHERE partition = $1
             AND uid <> $2
             AND lower(btrim(hostname)) = lower(btrim($3))
           """,
           [partition, written_uid, hostname]
         ) do
      {:ok, %{rows: [[1, matched_uid, _deleted_count, _deleted_uid]]}} when is_binary(matched_uid) ->
        record_hostname_review(written_uid, matched_uid, hostname, submitted_ip)
        :ok

      {:ok, %{rows: [[0, _live_uid, 1, tombstone_uid]]}} when is_binary(tombstone_uid) ->
        record_hostname_review(written_uid, tombstone_uid, hostname, submitted_ip)
        :ok

      {:ok, %{rows: [[live_count, _live_uid, _deleted_count, _deleted_uid]]}} when live_count >= 2 ->
        {:hostname_collision, %{hostname: hostname, partition: partition, count: live_count}}

      {:ok, %{rows: [[_live_count, _live_uid, _deleted_count, _deleted_uid]]}} ->
        :ok

      {:error, reason} ->
        Logger.warning("ManualDeviceCreator: failed to check hostname collisions for #{written_uid}: #{inspect(reason)}")

        :ok
    end
  end

  defp record_hostname_review(written_uid, matched_uid, hostname, submitted_ip) do
    DecisionLog.record(:policy_block, "hostname_agreement_not_identity", [written_uid, matched_uid],
      subject: submitted_ip,
      source: "manual_device_hostname",
      evidence: %{
        "name" => hostname,
        "ip" => submitted_ip,
        "incoming_device_uid" => written_uid,
        "existing_device_uid" => matched_uid
      }
    )
  end

  defp create_new_device(attrs, scope) do
    attrs = Map.put_new_lazy(attrs, :name, fn -> Map.get(attrs, :hostname) || Map.get(attrs, :ip) end)

    Device
    |> Ash.Changeset.for_create(:create, attrs)
    |> Ash.create(scope: scope)
  end

  defp find_existing_matches(scope, uid, device_data) do
    partition = device_data.partition

    with {:ok, uid_matches} <- lookup_by_uid(scope, uid),
         {:ok, ip_matches} <- lookup_by_ip(scope, device_data.ip, partition),
         {:ok, identifier_matches} <- lookup_by_ip_identifier(scope, device_data.ip, partition) do
      matches =
        []
        |> append_matches(:uid, uid_matches)
        |> append_matches(:ip, ip_matches)
        |> append_matches(:ip_identifier, identifier_matches)
        |> Enum.uniq_by(fn %{device: device} -> device.uid end)

      {:ok, matches}
    end
  end

  defp lookup_by_uid(scope, uid) when is_binary(uid) do
    Device
    |> Ash.Query.for_read(:read, %{include_deleted: true})
    |> Ash.Query.filter(uid == ^uid)
    |> Ash.read(scope: scope)
    |> Page.unwrap()
  end

  defp lookup_by_uid(_scope, _uid), do: {:ok, []}

  defp lookup_by_ip(scope, ip, partition) when is_binary(ip) and is_binary(partition) do
    Device
    |> Ash.Query.for_read(:read, %{include_deleted: true})
    |> Ash.Query.filter(ip == ^ip and partition == ^partition)
    |> Ash.read(scope: scope)
    |> Page.unwrap()
  end

  defp lookup_by_ip(_scope, _ip, _partition), do: {:ok, []}

  defp lookup_by_ip_identifier(scope, ip, partition) when is_binary(ip) and is_binary(partition) do
    DeviceIdentifier
    |> Ash.Query.for_read(:read)
    |> Ash.Query.filter(identifier_type == :ip and identifier_value == ^ip and partition == ^partition)
    |> Ash.read(scope: scope)
    |> Page.unwrap()
    |> case do
      {:ok, identifiers} ->
        identifiers
        |> Enum.map(& &1.device_id)
        |> Enum.uniq()
        |> load_identifier_devices(scope)

      {:error, _} = error ->
        error
    end
  end

  defp lookup_by_ip_identifier(_scope, _ip, _partition), do: {:ok, []}

  defp load_identifier_devices([], _scope), do: {:ok, []}

  defp load_identifier_devices(uids, scope) do
    Device
    |> Ash.Query.for_read(:read, %{include_deleted: true})
    |> Ash.Query.filter(uid in ^uids)
    |> Ash.read(scope: scope)
    |> Page.unwrap()
  end

  defp append_matches(matches, reason, devices) do
    matches ++ Enum.map(devices, &%{reason: reason, device: &1})
  end

  defp select_canonical_match(matches) do
    Enum.min_by(matches, &canonical_rank/1)
  end

  # Live rows always beat tombstones. A uid match on a merged-away device used
  # to rank 0 and then :restore, which races identity recon (StaleRecord) and
  # can undo a merge. Prefer the live IP survivor.
  defp canonical_rank(%{reason: :uid, device: %{deleted_at: nil}}), do: 0
  defp canonical_rank(%{reason: :ip, device: %{deleted_at: nil}}), do: 1
  defp canonical_rank(%{reason: :ip_identifier, device: %{deleted_at: nil}}), do: 2
  defp canonical_rank(%{reason: :uid}), do: 3
  defp canonical_rank(%{reason: :ip}), do: 4
  defp canonical_rank(%{reason: :ip_identifier}), do: 5
  defp canonical_rank(_match), do: 6

  defp duplicate_matches(matches, canonical) do
    matches
    |> Enum.reject(fn %{device: device} -> device.uid == canonical.device.uid end)
    |> Enum.uniq_by(fn %{device: device} -> device.uid end)
  end

  defp resolve_live_target(%Device{deleted_at: nil} = device, _scope), do: {:ok, device}

  defp resolve_live_target(%Device{uid: uid} = device, scope) do
    case reload_follow_canonical(uid, scope) do
      {:ok, %Device{deleted_at: nil} = live} ->
        {:ok, live}

      {:ok, %Device{} = tombstoned} ->
        restore_deleted(tombstoned, scope)

      {:error, :not_found} ->
        restore_deleted(device, scope)

      {:error, _} = error ->
        error
    end
  end

  # Atomic Ash.update on a tombstoned row raises StaleRecord because the
  # primary read filters deleted_at. Restore through include_deleted bulk
  # update, same as MergeEngine.recreate_device/3. An operator is adding the
  # device, so a retained tombstone (Device.retained_reasons/0) is restored too,
  # and so are the cameras its deletion retired.
  defp restore_deleted(%Device{uid: uid} = device, scope) do
    with {:ok, restored} <- restore_tombstone(device, scope),
         {:ok, _reactivated} <- CameraLifecycle.reactivate_device_cameras(uid, scope: scope) do
      {:ok, restored}
    end
  end

  defp restore_tombstone(%Device{uid: uid} = device, scope) do
    query =
      Device
      |> Ash.Query.for_read(:read, %{include_deleted: true})
      |> Ash.Query.filter(uid == ^uid)

    case Ash.bulk_update(query, :restore, %{allow_retained: true},
           scope: scope,
           return_errors?: true,
           return_records?: true
         ) do
      %Ash.BulkResult{status: :success, records: [restored | _]} ->
        hint_restored(uid)
        {:ok, restored}

      %Ash.BulkResult{status: :success} ->
        hint_restored(uid)
        Device.get_by_uid(uid, false, scope: scope)

      %Ash.BulkResult{errors: [error | _]} ->
        {:error, error}

      %Ash.BulkResult{errors: []} ->
        Device.get_by_uid(uid, false, scope: scope)

      other ->
        Logger.warning("Failed to restore #{uid} for CSV/manual upsert: #{inspect(other)}")
        {:error, {:restore_failed, device.uid}}
    end
  end

  # A bulk update sends no notifications.
  defp hint_restored(uid) do
    NotificationQueue.after_commit(fn -> DevicePubSub.broadcast_invalidated([uid]) end)
  end

  defp reload_follow_canonical(uid, scope) when is_binary(uid) do
    actor = SystemActor.system(:manual_device_readd)
    canonical_uid = IdentityReconciler.follow_canonical_device_id(uid, actor)

    Device
    |> Ash.Query.for_read(:read, %{include_deleted: true})
    |> Ash.Query.filter(uid == ^canonical_uid)
    |> Ash.read(scope: scope)
    |> Page.unwrap()
    |> case do
      {:ok, [found | _]} -> {:ok, found}
      {:ok, []} -> {:error, :not_found}
      {:error, _} = error -> error
    end
  end

  @doc false
  def update_existing_device(%Device{} = device, attrs, scope) do
    update_attrs = additional_update_attrs(device, attrs)

    # Inside this transaction Ash cannot send the update's notifications itself,
    # so they are sent once it commits.
    NotificationQueue.with_queue(fn ->
      Repo.transaction(fn ->
        with {:ok, device} <- put_type_ownership(device, update_attrs),
             {:ok, updated, notifications} <-
               device
               |> Ash.Changeset.for_update(:update, update_attrs)
               |> Ash.update(scope: scope, return_notifications?: true) do
          NotificationQueue.notify_after_commit(notifications)
          updated
        else
          {:error, reason} -> Repo.rollback(reason)
        end
      end)
    end)
  end

  @doc false
  # Merge policy for an existing inventory row: incoming tags/sources are added,
  # hostname is applied, IP fills only when blank, and an unknown CSV type does
  # not replace a richer existing type.
  def additional_update_attrs(device, attrs) when is_map(attrs) do
    incoming_tags = Map.get(attrs, :tags, %{})
    incoming_sources = Map.get(attrs, :discovery_sources, ["manual"])

    %{}
    |> put_if_present(:last_seen_time, Map.get(attrs, :last_seen_time))
    |> Map.put(:is_active, true)
    |> maybe_put_hostname(device, attrs)
    |> maybe_put_explicit_name(attrs)
    |> maybe_put_ip(device, attrs)
    |> maybe_put_if_blank(device, attrs, :mac)
    |> maybe_put_if_blank(device, attrs, :vendor_name)
    |> maybe_put_if_blank(device, attrs, :model)
    |> maybe_put_present_string(attrs, :zone)
    |> maybe_put_type(device, attrs)
    |> Map.put(:tags, merge_tags(Map.get(device, :tags), incoming_tags))
    |> Map.put(
      :discovery_sources,
      merge_discovery_sources(Map.get(device, :discovery_sources), incoming_sources)
    )
  end

  defp put_type_ownership(device, update) do
    submitted_ownership =
      case Map.fetch(update, :type) do
        {:ok, type} -> meaningful_type?(type)
        :error -> nil
      end

    case Repo.query(
           """
           UPDATE platform.ocsf_devices
           SET metadata = COALESCE(metadata, '{}'::jsonb) ||
             jsonb_build_object('type_manually_set', COALESCE(
               $2::boolean,
               metadata->'type_manually_set' = 'true'::jsonb,
               'manual' = ANY(COALESCE(discovery_sources, ARRAY[]::text[]))
                 AND lower(COALESCE(NULLIF(btrim(type), ''), 'unknown')) <> 'unknown'
             ))
           WHERE uid = $1
           RETURNING metadata, type, type_id
           """,
           [device.uid, submitted_ownership]
         ) do
      {:ok, %{rows: [[metadata, type, type_id]]}} ->
        {:ok, %{device | metadata: metadata, type: type, type_id: type_id}}

      {:ok, %{rows: []}} ->
        {:error, :not_found}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp meaningful_type?(type) when is_binary(type), do: String.downcase(String.trim(type)) not in ["", "unknown"]

  defp meaningful_type?(_type), do: false

  defp maybe_put_hostname(update, _device, attrs) do
    case Map.get(attrs, :hostname) do
      hostname when is_binary(hostname) and hostname != "" ->
        Map.merge(update, %{hostname: hostname, name: hostname})

      _ ->
        update
    end
  end

  defp maybe_put_explicit_name(update, attrs) do
    case Map.get(attrs, :name) do
      name when is_binary(name) and name != "" ->
        Map.put(update, :name, name)

      _ ->
        update
    end
  end

  defp maybe_put_if_blank(update, device, attrs, field) do
    incoming = Map.get(attrs, field)

    if present?(incoming) and blank?(Map.get(device, field)) do
      Map.put(update, field, incoming)
    else
      update
    end
  end

  defp maybe_put_present_string(update, attrs, field) do
    case Map.get(attrs, field) do
      value when is_binary(value) ->
        trimmed = String.trim(value)
        if trimmed == "", do: update, else: Map.put(update, field, trimmed)

      _ ->
        update
    end
  end

  defp maybe_put_ip(update, device, attrs) do
    incoming = Map.get(attrs, :ip)

    if present?(incoming) and blank?(Map.get(device, :ip)) do
      Map.put(update, :ip, incoming)
    else
      update
    end
  end

  defp maybe_put_type(update, device, attrs) do
    incoming_type = Map.get(attrs, :type)
    incoming_type_id = Map.get(attrs, :type_id, parse_type_id(incoming_type))

    cond do
      not present?(incoming_type) ->
        update

      known_type_id?(incoming_type_id) ->
        Map.merge(update, %{type: incoming_type, type_id: incoming_type_id})

      blank?(Map.get(device, :type)) ->
        Map.merge(update, %{type: incoming_type, type_id: incoming_type_id || 0})

      true ->
        update
    end
  end

  defp maybe_merge_metadata(device, %{metadata: metadata}, scope) when is_map(metadata) and map_size(metadata) > 0 do
    device
    |> Ash.Changeset.for_update(:merge_metadata, %{
      metadata_patch: Map.delete(metadata, "type_manually_set")
    })
    |> Ash.update(scope: scope)
  end

  defp maybe_merge_metadata(device, _device_data, _scope), do: {:ok, device}

  defp put_if_present(map, _key, nil), do: map
  defp put_if_present(map, key, value), do: Map.put(map, key, value)

  defp present?(value) when is_binary(value), do: String.trim(value) != ""
  defp present?(_value), do: false

  defp known_type_id?(type_id) when is_integer(type_id) and type_id > 0, do: true
  defp known_type_id?(_type_id), do: false

  defp merge_active_duplicates(duplicates, canonical) do
    duplicates
    |> Enum.filter(fn %{device: device} -> is_nil(device.deleted_at) end)
    |> Enum.reduce_while(:ok, fn %{device: device}, :ok ->
      case IdentityReconciler.merge_devices(device.uid, canonical.uid,
             actor: SystemActor.system(:manual_device_readd),
             reason: "manual_device_readd",
             details: %{
               "hostname" => canonical.hostname,
               "ip" => canonical.ip,
               "source" => "manual_device_creator"
             }
           ) do
        :ok ->
          {:cont, :ok}

        {:error, {:merge_blocked, guard}} ->
          Logger.info(
            "CSV/manual upsert left duplicate #{device.uid} beside #{canonical.uid} " <>
              "(merge blocked: #{guard})"
          )

          {:cont, :ok}

        {:error, reason} = error ->
          if Fence.stale?(reason) do
            Logger.warning("CSV/manual upsert skipped duplicate #{device.uid}: stale after identity change")

            {:cont, :ok}
          else
            {:halt, error}
          end

        other ->
          {:halt, {:error, other}}
      end
    end)
  end

  defp get_reconciled_device(uid, scope) do
    Device.get_by_uid(uid, false, scope: scope)
  end

  # `default` keeps the historical `manual:<ip>` seed so re-importing isolation
  # copies still matches the devices already in inventory. Other partitions
  # include the slug so the same address can exist as a second live device.
  defp generate_device_uid(ip, partition) when is_binary(ip) do
    seed =
      case coerce_partition(partition) do
        "default" -> "manual:#{ip}"
        other -> "manual:#{other}:#{ip}"
      end

    :sha256
    |> :crypto.hash(seed)
    |> Base.encode16(case: :lower)
    |> String.slice(0, 32)
  end

  defp generate_device_uid(_ip, _partition), do: Ash.UUIDv7.generate()

  defp hostname_resolver do
    Application.get_env(:serviceradar_web_ng, :device_hostname_resolver, HostnameResolver)
  end

  defp blank_to_nil(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp blank_to_nil(value), do: value

  defp blank?(nil), do: true
  defp blank?(value) when is_binary(value), do: String.trim(value) == ""
  defp blank?(_value), do: false

  defp stringify_metadata(metadata) when is_map(metadata) do
    Enum.reduce(metadata, %{}, fn {key, value}, acc ->
      case stringify_metadata_value(value) do
        nil -> acc
        string_value -> Map.put(acc, to_string(key), string_value)
      end
    end)
  end

  defp stringify_metadata(_metadata), do: %{}

  defp stringify_metadata_value(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp stringify_metadata_value(nil), do: nil
  defp stringify_metadata_value(value), do: value

  defp normalize_mac(value) when is_binary(value) do
    trimmed = String.trim(value)
    if trimmed == "", do: nil, else: String.upcase(trimmed)
  end

  defp normalize_mac(_value), do: nil

  @doc false
  @spec parse_type_id(term()) :: non_neg_integer()
  def parse_type_id(type) when is_binary(type) do
    case type |> String.trim() |> String.downcase() do
      "server" -> 1
      "desktop" -> 2
      "laptop" -> 3
      "iot" -> 7
      "camera" -> 7
      "firewall" -> 9
      "switch" -> 10
      "router" -> 12
      _ -> 0
    end
  end

  def parse_type_id(_type), do: 0

  defp normalize_tags(nil), do: %{}
  defp normalize_tags(tags) when is_map(tags), do: tags

  defp normalize_tags(tags) when is_list(tags) do
    Enum.reduce(tags, %{}, fn tag, acc ->
      case String.split(tag, "=", parts: 2) do
        [key, value] -> Map.put(acc, String.trim(key), String.trim(value))
        [key] -> Map.put(acc, String.trim(key), nil)
      end
    end)
  end

  defp normalize_tags(_tags), do: %{}

  defp merge_tags(existing, incoming) do
    Map.merge(normalize_tags(existing), normalize_tags(incoming))
  end

  defp merge_discovery_sources(existing, incoming) do
    (List.wrap(existing) ++ List.wrap(incoming) ++ ["manual"])
    |> Enum.reject(&is_nil/1)
    |> Enum.map(&to_string/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.uniq()
  end

  defp unique_uid_error?(%Invalid{errors: errors}) when is_list(errors) do
    Enum.any?(errors, &unique_uid_error_detail?/1)
  end

  defp unique_uid_error?(_error), do: false

  defp unique_ip_error?(%Invalid{errors: errors}) when is_list(errors) do
    Enum.any?(errors, &unique_ip_error_detail?/1)
  end

  defp unique_ip_error?(_error), do: false

  defp unique_ip_error_detail?(error) do
    fields = List.wrap(Map.get(error, :fields, [])) ++ List.wrap(Map.get(error, :field))
    constraint = to_string(Map.get(error, :constraint) || Map.get(error, :constraint_name) || "")
    message = to_string(Map.get(error, :message) || "")

    Enum.member?(fields, :ip) or
      String.contains?(constraint, "ocsf_devices_unique_active_ip_idx") or
      String.contains?(message, "ocsf_devices_unique_active_ip_idx")
  end

  defp unique_uid_error_detail?(%InvalidAttribute{field: field, message: message}) do
    field == :uid and is_binary(message) and String.contains?(message, "has already been taken")
  end

  defp unique_uid_error_detail?(%Ash.Error.Changes.InvalidChanges{} = error) do
    fields = Map.get(error, :fields, [])
    validation = Map.get(error, :validation)
    message = Map.get(error, :message)

    Enum.member?(List.wrap(fields), :uid) and
      (unique_validation?(validation) or
         (is_binary(message) and String.contains?(message, "has already been taken")))
  end

  defp unique_uid_error_detail?(_error), do: false

  defp unique_validation?(:unique), do: true
  defp unique_validation?({Ash.Resource.Validation.Uniqueness, _opts}), do: true
  defp unique_validation?(_validation), do: false
end
