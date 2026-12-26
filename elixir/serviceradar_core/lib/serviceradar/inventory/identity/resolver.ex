defmodule ServiceRadar.Inventory.Identity.Resolver do
  @moduledoc """
  Canonical device-ID resolution: strong-identifier lookups, IP/alias
  fallback, canonical selection among conflicting matches, and
  merge-audit canonical following (tombstone resurrection protection).

  An update carrying a source-authoritative identifier never resolves onto a
  record holding a different one, whatever identifier (a shared MAC, a MAC's
  hardware sibling) they share: the source-authoritative identifier decides,
  and the override is recorded (`SourceAuthorityGuard.record_overrides/1`).
  """

  alias ServiceRadar.Ash.Page
  alias ServiceRadar.Identity.AliasPolicy
  alias ServiceRadar.Identity.DeviceAliasState
  alias ServiceRadar.Inventory.Device
  alias ServiceRadar.Inventory.DeviceIdentifier
  alias ServiceRadar.Inventory.Identity.AliasGuard
  alias ServiceRadar.Inventory.Identity.Ids
  alias ServiceRadar.Inventory.Identity.Mac
  alias ServiceRadar.Inventory.Identity.MergeEngine
  alias ServiceRadar.Inventory.Identity.SourceAuthorityGuard
  alias ServiceRadar.Inventory.MergeAudit

  require Ash.Query
  require Logger

  @max_canonical_follow_depth 5

  @doc """
  Resolve a device update to a canonical ServiceRadar device ID.

  Returns the resolved device ID (either existing or newly generated), or
  `{:error, {:identifier_lookup_failed, reason}}` when an identifier lookup could not be
  answered: an unanswered lookup is never read as "no device holds this identifier".
  """
  @spec resolve_device_id(Ids.device_update(), keyword()) :: {:ok, String.t()} | {:error, term()}
  def resolve_device_id(update, opts \\ []) do
    actor = Keyword.get(opts, :actor)

    # Skip service component IDs
    if Ids.service_device_id?(update.device_id) do
      {:ok, update.device_id}
    else
      do_resolve_device_id(update, actor)
    end
  end

  @doc """
  Resolve a device update to a canonical device ID **and** the identity revision
  observed at resolution time.

  This is the read half of the identity fence. A consumer that resolves once and
  writes later pins the revision returned here and re-checks it at write time; if
  a merge, unmerge, split, alias invalidation or identifier reassignment happened
  in between, the revision has moved and the write is refused.

  Deliberately a separate function rather than a wider return type on
  `resolve_device_id/2`: that one has callers across ingest, sweep and the Ash
  action layer, and none of them wants a tuple.

  Returns `{:error, :identity_unresolved}` when the resolved id does not name a
  live device -- a service-component id, or a row tombstoned between the
  resolution and this read. A caller that cannot pin cannot fence, and should
  treat that as "re-resolve", never as "proceed unfenced".
  """
  @spec resolve_device_identity(Ids.device_update(), keyword()) ::
          {:ok, {String.t(), integer()}} | {:error, term()}
  def resolve_device_identity(update, opts \\ []) do
    actor = Keyword.get(opts, :actor)

    with {:ok, device_id} <- resolve_device_id(update, opts),
         {:ok, %Device{identity_revision: revision}} when is_integer(revision) <-
           Device.get_by_uid(device_id, false, actor: actor) do
      {:ok, {device_id, revision}}
    else
      {:error, _} = error -> error
      _ -> {:error, :identity_unresolved}
    end
  end

  defp do_resolve_device_id(update, actor) do
    ids = Ids.extract_strong_identifiers(update)
    refuse? = source_refusal(ids, actor)

    # Step 1: Lookup by strong identifiers (merge conflicts if multiple IDs found)
    {strong, overridden} = lookup_strong_identifiers(ids, actor, update.device_id, refuse?)

    {result, refused} =
      case strong do
        {:ok, device_id} when is_binary(device_id) and device_id != "" ->
          _ = AliasGuard.maybe_merge_ip_alias_device(device_id, ids, actor)

          {device_id, refused} =
            maybe_merge_hardware_mac_siblings(device_id, ids, update, actor, refuse?)

          {{:ok, device_id}, refused}

        {:error, _reason} = error ->
          {error, []}

        _ ->
          case lookup_hardware_mac_sibling_device(ids, update, actor, refuse?) do
            {device_id, refused} when is_binary(device_id) ->
              _ = AliasGuard.maybe_merge_ip_alias_device(device_id, ids, actor)
              {{:ok, device_id}, refused}

            {nil, refused} ->
              {resolve_fallback_device_id(update, ids, actor), refused}

            {:error, _reason} = error ->
              {error, []}
          end
      end

    with {:ok, device_id} <- result do
      record_source_overrides(update, ids, device_id, overridden ++ refused)
    end

    result
  end

  # The refusal predicate for an update carrying a source-authoritative
  # identifier: a record holding a different one is not a match
  # (`SourceAuthorityGuard.source_mismatch?/3`). `nil` for every other update.
  defp source_refusal(ids, actor) do
    if SourceAuthorityGuard.carries_source_id?(ids) do
      fn _id_type, device_id ->
        held = SourceAuthorityGuard.held_source_ids([device_id], actor)

        if SourceAuthorityGuard.source_mismatch?(ids, device_id, held),
          do: {:refuse, SourceAuthorityGuard.scoped_source_ids(held, device_id, ids)},
          else: :accept
      end
    end
  end

  defp record_source_overrides(_update, _ids, _device_id, []), do: :ok

  defp record_source_overrides(update, ids, device_id, overridden) do
    overridden = Enum.reject(overridden, &(&1.device_uid == device_id))

    if overridden != [] do
      _ =
        SourceAuthorityGuard.record_overrides([
          %{update: update, ids: ids, device_uid: device_id, overridden: overridden}
        ])
    end

    :ok
  end

  defp resolve_fallback_device_id(update, ids, actor) do
    case operator_deleted_agent_holder(ids, actor) do
      {:ok, nil} -> resolve_unmatched_device_id(update, ids, actor)
      {:ok, device_id} -> {:ok, device_id}
      {:error, reason} -> {:error, {:identifier_lookup_failed, reason}}
    end
  end

  # The operator-deleted device that holds the update's agent id. `trusted_match/4` trusts an
  # agent id only on a live device, so this is asked once nothing live matched: the check-in
  # then reaches the deleted device and is refused, instead of creating another record for it.
  defp operator_deleted_agent_holder(ids, actor) do
    if SourceAuthorityGuard.carries_source_id?(ids) do
      {:ok, nil}
    else
      partition = Ids.ids_get_partition(ids)

      :agent_id
      |> Ids.get_identifier_values(ids)
      |> Enum.reduce_while({:ok, nil}, fn agent_id, acc ->
        case lookup_device_identifier(:agent_id, agent_id, partition, actor) do
          {:ok, device_id} when is_binary(device_id) ->
            case operator_deleted_id?(device_id, actor) do
              {:ok, true} -> {:halt, {:ok, device_id}}
              {:ok, false} -> {:cont, acc}
              {:error, _reason} = error -> {:halt, error}
            end

          {:ok, nil} ->
            {:cont, acc}

          {:error, _reason} = error ->
            {:halt, error}
        end
      end)
    end
  end

  defp operator_deleted_id?(device_id, actor) do
    case Device.get_by_uid(device_id, true, actor: actor) do
      {:ok, %Device{} = device} -> {:ok, Device.operator_deleted?(device)}
      {:ok, nil} -> {:ok, false}
      {:error, error} -> if not_found?(error), do: {:ok, false}, else: {:error, error}
    end
  end

  defp resolve_unmatched_device_id(update, ids, actor) do
    cond do
      Ids.serviceradar_uuid?(update.device_id) ->
        {:ok, follow_canonical_device_id(update.device_id, actor)}

      Ids.has_strong_identifier?(ids) ->
        {:ok, follow_canonical_device_id(Ids.generate_deterministic_device_id(ids), actor)}

      true ->
        case lookup_by_ip(ids, actor) do
          {:ok, device_id} when is_binary(device_id) and device_id != "" ->
            {:ok, device_id}

          # An address lookup that could not be answered is not "nobody holds this address".
          # Minting here would put a second device on an address another device holds.
          {:error, reason} ->
            Logger.warning(
              "Identity resolution refused: address lookup failed: #{inspect(reason)}"
            )

            {:error, {:identifier_lookup_failed, reason}}

          _ ->
            {:ok, follow_canonical_device_id(Ids.generate_deterministic_device_id(ids), actor)}
        end
    end
  end

  @doc """
  Follow the merge-audit canonical mapping for a device ID.

  A device that was merged away must never be resurrected by a later update
  that re-derives its deterministic UID (or still carries the old `sr:` ID).
  When the given device is tombstoned by a merge, resolution follows the
  audit trail to the live canonical device. Live (or never-seen) IDs are
  returned unchanged, so unmerged/recreated devices are respected.

  Only a merge tombstone (`deleted_reason: "merged"`) is followed. A merge row
  outlives an unmerge, so a device that was merged, unmerged and later deleted
  for an unrelated reason still has one; following it would redirect the device
  to its former survivor, and together with any revival path would close a
  redirect cycle. Such a device resolves to itself.

  A merged-away id whose tombstone row is gone -- purged by
  `DeviceCleanupWorker` after retention, or merged before merges tombstoned
  instead of deleting -- is still followed: `merge_audit` outlives the row. It is
  followed through its newest merge row unless an unmerge reversed that merge
  (an unmerge row naming it in `details.original_merge_event_id`). Otherwise a
  source still carrying the old id would re-create the merged-away device.
  """
  @spec follow_canonical_device_id(String.t(), term()) :: String.t()
  def follow_canonical_device_id(device_id, actor) do
    case do_follow_canonical(device_id, actor, @max_canonical_follow_depth) do
      {:ok, canonical_id} ->
        canonical_id

      {:error, unresolved_id, reason} ->
        Logger.warning("Canonical follow failed for #{unresolved_id}: #{inspect(reason)}")
        unresolved_id
    end
  end

  @doc """
  Resolve a canonical ID for callers that must establish identity before changing state.

  Returns an error on failed reads or exhausted traversal, so incomplete resolution
  cannot authorize retiring a hosted relationship. The legacy follow API remains
  best-effort and returns the last reached ID in these cases.
  """
  @spec resolve_canonical_device_id(String.t(), term()) :: {:ok, String.t()} | {:error, term()}
  def resolve_canonical_device_id(device_id, actor) do
    case do_follow_canonical(device_id, actor, @max_canonical_follow_depth) do
      {:ok, canonical_id} -> {:ok, canonical_id}
      {:error, _unresolved_id, reason} -> {:error, reason}
    end
  end

  defp do_follow_canonical(device_id, _actor, 0),
    do: {:error, device_id, :canonical_resolution_depth_exceeded}

  defp do_follow_canonical(device_id, actor, depth) do
    with true <- Ids.serviceradar_uuid?(device_id),
         {:ok, canonical_id} when is_binary(canonical_id) and canonical_id != device_id <-
           redirect_target(device_id, actor) do
      do_follow_canonical(canonical_id, actor, depth - 1)
    else
      {:error, reason} -> {:error, device_id, reason}
      _ -> {:ok, device_id}
    end
  rescue
    e -> {:error, device_id, e}
  end

  # Where a merged-away id redirects, or nil when it does not.
  defp redirect_target(device_id, actor) do
    case Device.get_by_uid(device_id, true, actor: actor) do
      {:ok, %Device{deleted_at: %_{}, deleted_reason: "merged"}} ->
        latest_merge_target(device_id, actor)

      {:ok, %Device{}} ->
        {:ok, nil}

      {:ok, nil} ->
        purged_merge_target(device_id, actor)

      {:error, error} ->
        if not_found?(error), do: purged_merge_target(device_id, actor), else: {:error, error}
    end
  end

  defp not_found?(%Ash.Error.Query.NotFound{}), do: true

  defp not_found?(%Ash.Error.Invalid{errors: errors}),
    do: errors != [] and Enum.all?(errors, &not_found?/1)

  defp not_found?(_error), do: false

  # No row at all. The newest merge row from the id redirects it, unless an
  # unmerge reversed that merge: the id was then live again, and whatever
  # deleted it afterwards was not a merge. Rows with equal created_at (one-second
  # precision) prefer a merge that was not reversed, since a reversed merge must
  # precede the merge that followed it.
  defp purged_merge_target(device_id, actor) do
    query_opts = if actor, do: [actor: actor], else: []

    with {:ok, [_ | _] = merges} <-
           MergeAudit
           |> Ash.Query.filter(
             from_device_id == ^device_id and (is_nil(reason) or reason != "unmerge")
           )
           |> Ash.read(query_opts),
         {:ok, unmerges} <-
           MergeAudit
           |> Ash.Query.filter(to_device_id == ^device_id and reason == "unmerge")
           |> Ash.read(query_opts) do
      reversed = MapSet.new(unmerges, &reversed_merge_event_id/1)

      newest =
        Enum.max_by(merges, fn merge ->
          {created_unix(merge.created_at), not MapSet.member?(reversed, merge.event_id)}
        end)

      {:ok, if(MapSet.member?(reversed, newest.event_id), do: nil, else: newest.to_device_id)}
    else
      {:ok, []} -> {:ok, nil}
      {:error, _reason} = error -> error
    end
  end

  # A row without created_at sorts oldest.
  defp created_unix(%DateTime{} = created_at), do: DateTime.to_unix(created_at)
  defp created_unix(_created_at), do: 0

  defp reversed_merge_event_id(%MergeAudit{details: details}) when is_map(details),
    do: details["original_merge_event_id"] || details[:original_merge_event_id]

  defp reversed_merge_event_id(_unmerge), do: nil

  defp latest_merge_target(device_id, actor) do
    query_opts = if actor, do: [actor: actor], else: []

    MergeAudit
    # `unmerge` rows are symmetric cooldown/audit evidence, not canonical
    # redirects. Following one after the former survivor is later tombstoned
    # can otherwise redirect it to an arbitrary split/restored device.
    |> Ash.Query.filter(from_device_id == ^device_id and (is_nil(reason) or reason != "unmerge"))
    |> Ash.Query.sort(created_at: :desc)
    |> Ash.Query.limit(1)
    |> Ash.read(query_opts)
    |> case do
      {:ok, [%MergeAudit{to_device_id: to_device_id} | _]} -> {:ok, to_device_id}
      {:ok, []} -> {:ok, nil}
      {:error, _reason} = error -> error
    end
  end

  @doc """
  Lookup device by strong identifiers in priority order.

  Every record owning one of the update's globally-unique MACs takes part, not only the owner
  of the first MAC that matches: a device reporting several interfaces (a router, a switch)
  names one chassis, so records split across its MACs are a conflict to resolve rather than a
  choice to make silently. A locally-administered (randomized) MAC never adds a record to the
  conflict; it identifies nothing beyond the first match it already had.
  """
  @spec lookup_by_strong_identifiers(Ids.strong_identifiers(), term(), String.t() | nil) ::
          {:ok, String.t() | nil} | {:error, term()}
  def lookup_by_strong_identifiers(ids, actor, preferred_device_id \\ nil) do
    {result, overridden} =
      lookup_strong_identifiers(ids, actor, preferred_device_id, source_refusal(ids, actor))

    # Without a match the caller creates the update's deterministic record.
    with {:ok, device_id} <- result, [_ | _] <- overridden do
      target =
        device_id || follow_canonical_device_id(Ids.generate_deterministic_device_id(ids), actor)

      record_source_overrides(%{metadata: %{}}, ids, target, overridden)
    end

    result
  end

  # A locally administered MAC is not a strong identifier (`Ids.has_strong_identifier?/1`): it
  # never derives a uid. A record that registered one still owns that identifier row, so an
  # update carrying only such MACs still looks them up; registration decides which MACs a
  # source may claim (the census claims none of them), and `MergePolicy` refuses a merge over
  # an all-randomized match set.
  #
  # A lookup that fails is not a miss. Reading "the identifier store could not answer" as "no
  # device holds this identifier" sends the update to its deterministic uid and mints a second
  # device beside the one that holds the identifier -- under database pressure an agent split off
  # the device carrying its agent_id this way. The failure is returned instead, so the caller
  # retries on its next check-in rather than acting on an answer it never got.
  defp lookup_strong_identifiers(ids, actor, preferred_device_id, refuse?) do
    if Ids.has_strong_identifier?(ids) or Ids.mac_lookup_values(ids) != [] do
      case lookup_governed_matches(ids, actor, refuse?) do
        {:ok, first_matches, overridden} ->
          case resolve_strong_matches(ids, first_matches, actor, preferred_device_id, refuse?) do
            {:error, reason} ->
              Logger.warning(
                "Identity resolution refused: strong identifier lookup failed: #{inspect(reason)}"
              )

              {{:error, {:identifier_lookup_failed, reason}}, []}

            result ->
              {result, overridden}
          end

        {:error, reason} ->
          Logger.warning(
            "Identity resolution refused: strong identifier lookup failed: #{inspect(reason)}"
          )

          {{:error, {:identifier_lookup_failed, reason}}, []}
      end
    else
      {{:ok, nil}, []}
    end
  end

  defp resolve_strong_matches(ids, first_matches, actor, preferred_device_id, refuse?) do
    case hardware_mac_owner_matches(ids, first_matches, actor, refuse?) do
      {:error, _reason} = error ->
        error

      {:ok, owner_matches} ->
        matches = Enum.to_list(first_matches) ++ owner_matches

        case match_device_ids(matches) do
          [] ->
            {:ok, nil}

          [device_id] ->
            {:ok, device_id}

          device_ids ->
            canonical_id = select_canonical_device_id(preferred_device_id, matches, actor)
            _ = MergeEngine.merge_conflicting_devices(canonical_id, device_ids, matches, actor)
            {:ok, canonical_id}
        end
    end
  end

  # Owners of the update's other globally-unique MACs, as `{:mac, match}` pairs in MAC order,
  # beyond the first MAC match `lookup_identifier_matches/2` already found. One query. An owner
  # the source-authoritative guard refuses stays out; `lookup_governed_matches/3` already
  # reported it as overridden.
  defp hardware_mac_owner_matches(ids, first_matches, actor, refuse?) do
    first_mac =
      case Map.get(first_matches, :mac) do
        %{value: value} -> value
        _ -> nil
      end

    values =
      :mac
      |> Ids.get_identifier_values(ids)
      |> Mac.universal_macs()
      |> MapSet.delete(first_mac)
      |> Enum.sort()

    case lookup_mac_owners(values, Ids.ids_get_partition(ids), actor) do
      {:error, _reason} = error ->
        error

      {:ok, owner_matches} ->
        {:ok,
         Enum.filter(owner_matches, fn {id_type, %{device_id: device_id}} ->
           is_nil(refuse?) or refuse?.(id_type, device_id) == :accept
         end)}
    end
  end

  defp lookup_mac_owners([], _partition, _actor), do: {:ok, []}

  defp lookup_mac_owners(values, partition, actor) do
    query_opts = if actor, do: [actor: actor], else: []

    DeviceIdentifier
    |> Ash.Query.filter(
      identifier_type == :mac and identifier_value in ^values and partition == ^partition
    )
    |> Ash.read(query_opts)
    |> Page.unwrap()
    |> case do
      {:ok, identifiers} ->
        {:ok,
         identifiers
         |> Enum.map(&{:mac, %{value: &1.identifier_value, device_id: &1.device_id}})
         |> Enum.sort_by(fn {:mac, %{value: value}} -> value end)}

      {:error, reason} ->
        Logger.warning("Failed to look up MAC owners: #{inspect(reason)}")
        {:error, reason}
    end
  rescue
    e ->
      Logger.warning("Failed to look up MAC owners: #{inspect(e)}")
      {:error, e}
  end

  defp match_device_ids(matches) do
    matches
    |> Enum.map(fn {_id_type, %{device_id: device_id}} -> device_id end)
    |> Enum.uniq()
  end

  defp lookup_device_identifier(id_type, id_value, partition, actor) do
    query_opts = if actor, do: [actor: actor], else: []

    DeviceIdentifier
    |> Ash.Query.for_read(:lookup, %{
      identifier_type: id_type,
      identifier_value: id_value,
      partition: partition
    })
    |> Ash.read(query_opts)
    |> case do
      {:ok, [identifier | _]} -> {:ok, identifier.device_id}
      {:ok, []} -> {:ok, nil}
      {:error, _} = error -> error
    end
  rescue
    e ->
      Logger.warning("Failed to lookup device identifier: #{inspect(e)}")
      {:error, e}
  end

  @doc """
  Lookup device by IP address (weak identifier).
  """
  @spec lookup_by_ip(Ids.strong_identifiers(), term(), keyword()) ::
          {:ok, String.t() | nil} | {:error, term()}
  def lookup_by_ip(ids, actor, opts \\ []) do
    allow_strong = Keyword.get(opts, :allow_strong, false)
    ip = Ids.ids_get_string(ids, :ip)
    partition = Ids.ids_get_partition(ids)

    if (Ids.has_strong_identifier?(ids) and not allow_strong) or ip == "" do
      {:ok, nil}
    else
      case lookup_alias_device_id(ip, partition, actor) do
        {:ok, device_id} when is_binary(device_id) and device_id != "" ->
          {:ok, device_id}

        {:error, _} = error ->
          error

        _ ->
          do_lookup_by_ip(ip, partition, actor)
      end
    end
  end

  defp do_lookup_by_ip(ip, partition, actor) do
    query_opts = if actor, do: [actor: actor], else: []

    Device
    |> Ash.Query.for_read(:by_ip, %{ip: ip, partition: partition})
    |> Ash.read(query_opts)
    |> Page.unwrap()
    |> case do
      {:ok, devices} ->
        {:ok, select_ip_device_id(devices)}

      {:error, _} = error ->
        error
    end
  rescue
    e ->
      Logger.warning("Failed to lookup device by IP: #{inspect(e)}")
      {:error, e}
  end

  @doc """
  Lookup a confirmed/updated alias device ID for the given IP: the first of
  `lookup_alias_device_ids/4`, whose `:except` it takes.

  If no confirmed/updated alias is found and `include_detected: true` is passed,
  also checks for detected aliases as a fallback, leaving out the same device.
  """
  @spec lookup_alias_device_id(String.t(), String.t() | nil, term(), keyword()) ::
          {:ok, String.t() | nil} | {:error, term()}
  def lookup_alias_device_id(ip, partition, actor, opts \\ []) do
    if AliasPolicy.valid_alias_ip?(ip) do
      do_lookup_alias_device_id(ip, partition, actor, opts)
    else
      {:ok, nil}
    end
  end

  defp do_lookup_alias_device_id(ip, partition, actor, opts) do
    case read_alias_device_ids(ip, partition, actor, opts) do
      {:ok, [device_id | _]} ->
        {:ok, device_id}

      {:ok, []} ->
        # No confirmed alias - check detected aliases if requested
        if Keyword.get(opts, :include_detected, false) do
          lookup_detected_alias_device_id(ip, partition, actor, Keyword.get(opts, :except))
        else
          {:ok, nil}
        end

      {:error, _} = error ->
        error
    end
  end

  @doc """
  The devices holding a confirmed/updated alias of the given IP, best first
  (`DeviceAliasState.holder_sort/0`). Rows are per device, so several devices can hold one.
  `:except` leaves out one device's own row.
  """
  @spec lookup_alias_device_ids(String.t(), String.t() | nil, term(), keyword()) ::
          {:ok, [String.t()]} | {:error, term()}
  def lookup_alias_device_ids(ip, partition, actor, opts \\ []) do
    if AliasPolicy.valid_alias_ip?(ip) do
      read_alias_device_ids(ip, partition, actor, opts)
    else
      {:ok, []}
    end
  end

  defp read_alias_device_ids(ip, partition, actor, opts) do
    query_opts = if actor, do: [actor: actor], else: []

    query =
      DeviceAliasState
      |> Ash.Query.filter(
        alias_type == :ip and alias_value == ^ip and state in [:confirmed, :updated]
      )
      |> maybe_filter_alias_partition(partition)
      |> maybe_exclude_alias_device(Keyword.get(opts, :except))
      |> Ash.Query.sort(DeviceAliasState.holder_sort())

    case Ash.read(query, query_opts) do
      {:ok, rows} -> {:ok, rows |> Enum.map(& &1.device_id) |> Enum.uniq()}
      {:error, _} = error -> error
    end
  rescue
    e ->
      Logger.warning("Failed to lookup device by alias IP: #{inspect(e)}")
      {:error, e}
  end

  defp lookup_detected_alias_device_id(ip, partition, actor, except) do
    query_opts = if actor, do: [actor: actor], else: []

    query =
      DeviceAliasState
      |> Ash.Query.filter(alias_type == :ip and alias_value == ^ip and state == :detected)
      |> maybe_filter_alias_partition(partition)
      |> maybe_exclude_alias_device(except)
      # Prefer aliases with more sightings
      |> Ash.Query.sort(sighting_count: :desc, first_seen_at: :asc, device_id: :asc)

    case Ash.read(query, query_opts) do
      {:ok, [%DeviceAliasState{device_id: device_id} | _]} -> {:ok, device_id}
      {:ok, []} -> {:ok, nil}
      {:error, _} = error -> error
    end
  rescue
    e ->
      Logger.warning("Failed to lookup detected alias for IP: #{inspect(e)}")
      {:error, e}
  end

  defp maybe_exclude_alias_device(query, nil), do: query

  defp maybe_exclude_alias_device(query, device_id),
    do: Ash.Query.filter(query, device_id != ^device_id)

  def maybe_filter_alias_partition(query, nil), do: query
  def maybe_filter_alias_partition(query, ""), do: query

  def maybe_filter_alias_partition(query, partition) do
    Ash.Query.filter(query, partition == ^partition)
  end

  @doc """
  The update's identifier matches as `%{identifier_type => %{value: _, device_id: _}}`. When
  the identifier store cannot be read the result is empty: no match, so nothing is merged.
  """
  def lookup_identifier_matches(ids, actor) do
    case lookup_governed_matches(ids, actor, source_refusal(ids, actor)) do
      {:ok, matches, _overridden} -> matches
      {:error, _reason} -> %{}
    end
  end

  defp lookup_governed_matches(ids, actor, nil) do
    with {:ok, matches} <- lookup_all_matches(ids, actor), do: {:ok, matches, []}
  end

  # Every value of every type is looked up, so each record the source-authoritative
  # identifier overrides is reported, not only the first one met; the first
  # accepted value of a type is its match.
  defp lookup_governed_matches(ids, actor, refuse?) do
    partition = Ids.ids_get_partition(ids)

    pairs =
      for id_type <- Ids.identifier_priority(),
          id_value <- Ids.get_identifier_values(id_type, ids),
          do: {id_type, id_value}

    pairs
    |> Enum.reduce_while({:ok, %{}, []}, fn {id_type, id_value}, {:ok, matches, overridden} ->
      case trusted_match(id_type, id_value, partition, actor) do
        {:ok, nil} ->
          {:cont, {:ok, matches, overridden}}

        {:ok, device_id} ->
          {:cont, govern_match(refuse?, id_type, id_value, device_id, matches, overridden)}

        {:error, _reason} = error ->
          {:halt, error}
      end
    end)
    |> case do
      {:ok, matches, overridden} -> {:ok, matches, Enum.reverse(overridden)}
      {:error, _reason} = error -> error
    end
  end

  defp govern_match(refuse?, id_type, id_value, device_id, matches, overridden) do
    case refuse?.(id_type, device_id) do
      :accept ->
        {:ok, Map.put_new(matches, id_type, %{value: id_value, device_id: device_id}), overridden}

      {:refuse, source_ids} ->
        refused = %{
          device_uid: device_id,
          identifier_type: id_type,
          identifier_value: id_value,
          source_ids: source_ids
        }

        {:ok, matches, [refused | overridden]}
    end
  end

  # `{:ok, device_id}` for a trusted holder, `{:ok, nil}` when no record holds the value (or the
  # holder is not trusted with it), `{:error, reason}` when the lookup itself failed.
  defp trusted_match(id_type, id_value, partition, actor) do
    case lookup_device_identifier(id_type, id_value, partition, actor) do
      {:ok, device_id} when is_binary(device_id) and device_id != "" ->
        if trusted_identifier_match?(id_type, id_value, device_id, actor),
          do: {:ok, device_id},
          else: {:ok, nil}

      {:ok, _none} ->
        {:ok, nil}

      {:error, _reason} = error ->
        error
    end
  end

  defp lookup_all_matches(ids, actor) do
    partition = Ids.ids_get_partition(ids)

    Enum.reduce_while(Ids.identifier_priority(), {:ok, %{}}, fn id_type, {:ok, acc} ->
      case first_trusted_match(id_type, Ids.get_identifier_values(id_type, ids), partition, actor) do
        {:ok, nil} -> {:cont, {:ok, acc}}
        {:ok, match} -> {:cont, {:ok, Map.put(acc, id_type, match)}}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
  end

  defp first_trusted_match(id_type, id_values, partition, actor) do
    Enum.reduce_while(id_values, {:ok, nil}, fn id_value, acc ->
      case trusted_match(id_type, id_value, partition, actor) do
        {:ok, nil} -> {:cont, acc}
        {:ok, device_id} -> {:halt, {:ok, %{value: id_value, device_id: device_id}}}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
  end

  defp trusted_identifier_match?(:agent_id, agent_id, device_id, actor) do
    case Device.get_by_uid(device_id, true, actor: actor) do
      {:ok, %Device{deleted_at: %_{} = _deleted_at}} ->
        false

      {:ok, %Device{agent_id: existing_agent_id}} ->
        existing_agent_id = existing_agent_id |> to_string() |> String.trim()
        existing_agent_id == "" or existing_agent_id == agent_id

      _ ->
        true
    end
  rescue
    _ -> true
  end

  defp trusted_identifier_match?(_id_type, _id_value, _device_id, _actor), do: true

  @doc """
  The survivor among the devices `matches` name: the preferred device when it is one of them,
  else the owner of the highest-priority identifier, else the most recently seen. A live match
  wins over a device an operator deleted, unless a source-authoritative identifier names that
  device. `matches` is a map or a list of `{identifier_type, %{value: _, device_id: _}}` pairs.
  """
  def select_canonical_device_id(preferred_device_id, matches, actor) do
    device_ids = match_device_ids(matches)

    candidate =
      if Ids.serviceradar_uuid?(preferred_device_id) and preferred_device_id in device_ids do
        preferred_device_id
      else
        case highest_priority_match(matches) do
          nil -> most_recent_device_id(device_ids, actor)
          device_id -> device_id
        end
      end

    prefer_live_over_operator_deleted(candidate, matches, device_ids, actor)
  end

  defp prefer_live_over_operator_deleted(nil, _matches, _device_ids, _actor), do: nil

  defp prefer_live_over_operator_deleted(candidate, matches, device_ids, actor) do
    with {:ok, states} <- matched_device_states(device_ids, actor),
         :operator_deleted <- Map.get(states, candidate),
         false <- source_id_names?(matches, candidate) do
      live_matches =
        Enum.filter(matches, fn {_id_type, %{device_id: device_id}} ->
          Map.get(states, device_id) == :live
        end)

      live_ids = match_device_ids(live_matches)

      highest_priority_match(live_matches) || most_recent_device_id(live_ids, actor) ||
        candidate
    else
      _ -> candidate
    end
  end

  @doc """
  Whether `device_id` is live and `candidate`, chosen from `matches`, is a device an operator
  deleted that no source-authoritative identifier in `matches` names: the live device then
  keeps the update. `{:error, reason}` when the devices cannot be read.
  """
  @spec keep_live_over_operator_deleted?(String.t(), String.t(), term(), term()) ::
          {:ok, boolean()} | {:error, term()}
  def keep_live_over_operator_deleted?(device_id, candidate, matches, actor) do
    with {:ok, states} <- matched_device_states(Enum.uniq([device_id, candidate]), actor) do
      {:ok,
       Map.get(states, device_id) == :live and Map.get(states, candidate) == :operator_deleted and
         not source_id_names?(matches, candidate)}
    end
  end

  defp source_id_names?(matches, device_id) do
    source_types = SourceAuthorityGuard.source_identifier_types()

    Enum.any?(matches, fn {id_type, match} ->
      id_type in source_types and match.device_id == device_id
    end)
  end

  defp matched_device_states(device_ids, actor) do
    query_opts = if actor, do: [actor: actor], else: []

    Device
    |> Ash.Query.for_read(:read, %{include_deleted: true})
    |> Ash.Query.filter(uid in ^device_ids)
    |> Ash.Query.select([:uid, :deleted_at, :deleted_reason])
    |> Ash.read(query_opts)
    |> Page.unwrap()
    |> case do
      {:ok, devices} ->
        {:ok,
         Map.new(devices, fn device ->
           state =
             cond do
               is_nil(device.deleted_at) -> :live
               Device.operator_deleted?(device) -> :operator_deleted
               true -> :deleted
             end

           {device.uid, state}
         end)}

      {:error, _reason} = error ->
        error
    end
  end

  defp highest_priority_match(matches) do
    Enum.find_value(Ids.identifier_priority(), fn id_type ->
      Enum.find_value(matches, fn
        {^id_type, %{device_id: device_id}} -> device_id
        _ -> nil
      end)
    end)
  end

  # `{device_id | nil, refused}`, or `{:error, reason}` when a sibling lookup failed: a failed
  # lookup is not a miss (see `lookup_strong_identifiers/4`).
  defp lookup_hardware_mac_sibling_device(ids, update, actor, refuse?) do
    partition = Ids.ids_get_partition(ids)
    refuse? = refuse? || fn _id_type, _device_id -> :accept end

    ids
    |> sibling_mac_candidates(update)
    |> Enum.reduce_while({nil, []}, fn mac, {found, refused} = acc ->
      case sibling_mac_owner(mac, partition, actor) do
        {:ok, nil} ->
          {:cont, acc}

        {:ok, device_id} ->
          {:cont, govern_sibling(refuse?, mac, device_id, found, refused)}

        {:error, reason} ->
          {:halt, {:error, {:identifier_lookup_failed, reason}}}
      end
    end)
    |> case do
      {:error, _reason} = error -> error
      {device_id, refused} -> {device_id, Enum.reverse(refused)}
    end
  end

  defp sibling_mac_owner(mac, partition, actor) do
    case Mac.hardware_mac_sibling(mac) do
      sibling when is_binary(sibling) ->
        case lookup_device_identifier(:mac, sibling, partition, actor) do
          {:ok, device_id} when is_binary(device_id) and device_id != "" -> {:ok, device_id}
          {:ok, _none} -> {:ok, nil}
          {:error, _reason} = error -> error
        end

      _no_sibling ->
        {:ok, nil}
    end
  end

  defp govern_sibling(refuse?, mac, device_id, found, refused) do
    case refuse?.(:mac, device_id) do
      :accept ->
        {found || device_id, refused}

      {:refuse, source_ids} ->
        refusal = %{
          device_uid: device_id,
          identifier_type: :mac,
          identifier_value: mac,
          source_ids: source_ids
        }

        {found, [refusal | refused]}
    end
  end

  # Prefer the universally-administered MAC as the survivor so a UniFi WAN
  # identity absorbs the SNMP LAN sibling, not the other way around.
  defp maybe_merge_hardware_mac_siblings(device_id, ids, update, actor, refuse?) do
    partition = Ids.ids_get_partition(ids)
    refuse? = refuse? || fn _id_type, _device_id -> :accept end

    {device_id, refused} =
      ids
      |> sibling_mac_candidates(update)
      |> Enum.reduce({device_id, []}, fn mac, {acc, refused} ->
        case merge_hardware_mac_sibling(acc, mac, partition, actor, refuse?) do
          {:refused, refusal} -> {acc, [refusal | refused]}
          merged -> {merged, refused}
        end
      end)

    {device_id, Enum.reverse(refused)}
  end

  defp merge_hardware_mac_sibling(device_id, mac, partition, actor, refuse?) do
    sibling = Mac.hardware_mac_sibling(mac)

    with true <- is_binary(sibling),
         {:ok, other_id} when is_binary(other_id) and other_id != device_id <-
           lookup_device_identifier(:mac, sibling, partition, actor) do
      case refuse?.(:mac, other_id) do
        :accept ->
          merge_hardware_mac_pair(device_id, other_id, mac, sibling, actor)

        {:refuse, source_ids} ->
          {:refused,
           %{
             device_uid: other_id,
             identifier_type: :mac,
             identifier_value: mac,
             source_ids: source_ids
           }}
      end
    else
      _ -> device_id
    end
  end

  defp merge_hardware_mac_pair(device_id, other_id, mac, sibling, actor) do
    {from_id, to_id} = hardware_mac_merge_direction(device_id, other_id, mac)

    case MergeEngine.merge_devices(from_id, to_id,
           actor: actor,
           reason: "hardware_mac_sibling",
           details: %{
             source: "identity_reconciler",
             mac: mac,
             sibling_mac: sibling
           }
         ) do
      :ok -> to_id
      _ -> device_id
    end
  end

  defp hardware_mac_merge_direction(device_id, other_id, incoming_mac) do
    if Mac.locally_administered_mac?(incoming_mac) do
      {device_id, other_id}
    else
      {other_id, device_id}
    end
  end

  defp sibling_mac_candidates(ids, update) do
    metadata =
      case update do
        %{metadata: metadata} when is_map(metadata) -> metadata
        %{"metadata" => metadata} when is_map(metadata) -> metadata
        _ -> %{}
      end

    (Ids.mac_lookup_values(ids) ++ alt_macs_from_metadata(metadata))
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
  end

  defp alt_macs_from_metadata(metadata) when is_map(metadata) do
    metadata
    |> Enum.flat_map(fn {key, _} ->
      key = to_string(key)

      if String.starts_with?(key, "alt_mac:") do
        Mac.normalize_mac_list(String.trim_leading(key, "alt_mac:"))
      else
        []
      end
    end)
    |> Enum.uniq()
  end

  def most_recent_device_id([], _actor), do: nil

  def most_recent_device_id(device_ids, actor) do
    query =
      Device
      |> Ash.Query.filter(uid in ^device_ids)
      |> Ash.Query.for_read(:read, %{}, actor: actor)

    case Page.unwrap(Ash.read(query, actor: actor)) do
      {:ok, devices} when devices != [] ->
        devices
        |> Enum.max_by(fn device -> device.last_seen_time || ~U[1970-01-01 00:00:00Z] end)
        |> Map.get(:uid)

      {:ok, _} ->
        List.first(device_ids)

      {:error, _} ->
        List.first(device_ids)
    end
  end

  defp select_ip_device([]), do: nil

  defp select_ip_device(devices) do
    valid_devices =
      Enum.reject(devices, fn device ->
        metadata = device.metadata || %{}

        Map.has_key?(metadata, "_merged_into") or
          String.downcase(to_string(metadata["_deleted"] || "")) == "true" or
          not is_nil(device.deleted_at) or
          Ids.service_device_id?(device.uid)
      end)

    candidates = Enum.filter(valid_devices, &Ids.serviceradar_uuid?(&1.uid))
    candidates = if candidates == [], do: valid_devices, else: candidates

    Enum.max_by(candidates, &device_seen_score/1, fn -> nil end)
  end

  defp select_ip_device_id(devices) do
    case select_ip_device(devices) do
      %Device{uid: uid} ->
        if Ids.serviceradar_uuid?(uid), do: uid

      _ ->
        nil
    end
  end

  defp device_seen_score(device) do
    case device.last_seen_time do
      %DateTime{} = dt -> DateTime.to_unix(dt, :second)
      _ -> 0
    end
  end
end
