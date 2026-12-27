defmodule ServiceRadar.Inventory.Identity.BatchResolver do
  @moduledoc """
  Batch device resolution fed by preloaded lookup maps for bulk ingest paths.
  Batch-specific tombstone and redirect rules are documented in
  `docs/docs/dire-identity-model.md` under "Resolution order (single and batch)".

  Candidate decision order per update, before final-target checks:

    1. service-component IDs pass through
    2. a retired source-authoritative identifier returned to a record
       (`SourceReactivation.resolve/3`, the lookups' `reactivated`) resolves to
       that record
    3. strong-identifier match from the preloaded identifier map
       (agent_id matches are trusted-checked; merged-away devices are
       followed to their canonical survivor). An update carrying a
       source-authoritative identifier never matches a record holding a
       different one: the source-authoritative identifier decides, the shared
       identifier is evidence only, and the override is recorded
       (`SourceAuthorityGuard.record_overrides/1`).
    4. a retired source-authoritative identifier re-issued
       (`SourceReactivation.resolve/3`, the lookups' `reissued`) resolves to
       the uid it was re-issued to
    5. an `agent_id` held only by an operator-deleted device (when no live
       match was found and the update carries no source-authoritative id)
       resolves to that tombstone so the check-in is refused rather than
       creating another record
    6. pre-set `sr:` device_id — a hint only, canonical-followed
    7. deterministic UID when strong identifiers exist (canonical-followed);
       a locally administered MAC is not one (`Ids.has_strong_identifier?/1`)
    8. IP/alias map fallback ONLY when no strong identifier is present
    9. deterministic (IP-seeded) or random UID

  Step 8's gate is load-bearing: resolving strong-identified updates by
  IP collapsed distinct integration devices onto whichever device
  happened to hold the IP (the 500-per-batch integration_id pile-ups).

  An update carrying a re-issued identifier is never resolved to a record that
  held it, whichever step decided: it goes to the uid the identifier was
  re-issued to instead.

  An update naming a hypervisor guest (a Proxmox v3 guest reference) is never
  resolved to a record that holds a different live guest, whichever step chose
  the record (`GuestIdentityGuard.added_guests/2`, change
  `prevent-multi-guest-device-records`): it goes to the guest's own reseeded uid,
  claims its reference there for the rest of the batch, and the refusal is
  recorded as a `guard_block` decision `distinct_guest_identity`.
  """

  alias ServiceRadar.Ash.Page
  alias ServiceRadar.Inventory.Device
  alias ServiceRadar.Inventory.DeviceIdentifier
  alias ServiceRadar.Inventory.Identity.DecisionLog
  alias ServiceRadar.Inventory.Identity.GuestIdentityGuard
  alias ServiceRadar.Inventory.Identity.Ids
  alias ServiceRadar.Inventory.Identity.Mac
  alias ServiceRadar.Inventory.Identity.MergeEngine
  alias ServiceRadar.Inventory.Identity.Resolver
  alias ServiceRadar.Inventory.Identity.SourceAuthorityGuard
  alias ServiceRadar.Inventory.Identity.SourceReactivation
  alias ServiceRadar.Inventory.MergeAudit

  require Ash.Query
  require Logger

  # Non-MAC strong identifiers that anchor an existing canonical. A shared
  # value of any of these (notably armis_device_id, which an Armis "device"
  # aggregates across a whole scanned subnet) must NOT collapse a record that
  # carries its own distinct hardware MAC onto that canonical — see
  # `distinct_mac_veto?/3`.
  @non_mac_strong_identifiers [
    :armis_device_id,
    :integration_id,
    :netbox_device_id,
    :hardware_serial,
    :tls_certificate_fingerprint
  ]

  @type lookup_key :: {atom(), String.t(), String.t()}
  @type lookups :: %{
          required(:identifiers) => %{lookup_key() => String.t()},
          required(:ip) => %{String.t() => String.t()},
          optional(:reactivated) => %{lookup_key() => String.t()},
          optional(:reissued) => %{lookup_key() => SourceReactivation.reissue()}
        }

  @doc """
  Resolve a batch of `{update, ids}` pairs.

  Returns `{resolved, strong_uids}` where `resolved` is `[{update, device_id}]`
  in input order and `strong_uids` is the set of device IDs that were claimed
  by updates carrying strong identifiers (such records must never be
  IP-remapped onto other devices by conflict recovery).
  """
  @spec resolve_batch([{map(), Ids.strong_identifiers()}], lookups(), term()) ::
          {[{map(), String.t()}], MapSet.t()}
  def resolve_batch(updates_with_ids, lookups, actor) do
    preloads = %{
      identifiers: lookups.identifiers,
      trusted: preload_agent_trust(updates_with_ids, lookups, actor),
      canonical_macs: preload_canonical_macs(updates_with_ids, lookups, actor),
      source_ids: preload_source_ids(updates_with_ids, lookups, actor),
      retained: preload_retained(updates_with_ids, lookups, actor),
      reactivated: Map.get(lookups, :reactivated, %{}),
      reissued: Map.get(lookups, :reissued, %{})
    }

    # Phase 1: candidate decision per update (no per-update queries). Each
    # resolved update claims its source-authoritative identifier on the device
    # it resolved to, so a later update in the batch carrying a different one
    # is refused that device exactly as if the database already held the claim.
    {candidates_rev, _ip_map, source_ids} =
      Enum.reduce(updates_with_ids, {[], lookups.ip, preloads.source_ids}, fn
        {update, ids}, {acc, ip_map, claimed} ->
          device_id = resolve_one(update, ids, ip_map, %{preloads | source_ids: claimed})

          # Later weak updates in the same batch may adopt this device by IP;
          # strong-identified updates never consult the IP map.
          ip_map =
            case ids.ip do
              ip when is_binary(ip) and ip != "" -> Map.put(ip_map, ip, device_id)
              _ -> ip_map
            end

          {[{update, ids, device_id} | acc], ip_map,
           SourceAuthorityGuard.claim(claimed, ids, device_id)}
      end)

    preloads = %{preloads | source_ids: source_ids}

    candidates = Enum.reverse(candidates_rev)

    # Phase 2: bulk queries find tombstoned candidates and candidates whose row
    # is gone but that were merged away; only those are canonical-followed
    # (merged-away IDs must not be resurrected, purged or not).
    canonical = canonical_mapping(candidates, actor)

    redirect_targets =
      canonical
      |> Map.values()
      |> Enum.uniq()
      |> Enum.reject(&Map.has_key?(preloads.source_ids, &1))

    preloads = %{
      preloads
      | source_ids:
          Map.merge(
            preloads.source_ids,
            SourceAuthorityGuard.held_source_ids(redirect_targets, actor)
          )
    }

    # Phase 3: if this batch already owns both sides of a UAA/LAA NIC pair
    # on different devices, merge the LAA sibling into the UAA survivor
    # before upsert. Identifier ownership is never stolen by upsert.
    candidates =
      heal_hardware_mac_siblings(candidates, preloads, actor)

    preloads =
      Map.merge(preloads, %{
        guests: preload_guest_refs(candidates, canonical, actor),
        guest_claims: %{}
      })

    unrevivable = unrevivable_source_targets(candidates, canonical, preloads.reissued, actor)

    {resolved_rev, strong, overrides_rev, {_final_source_ids, _guest_claims}, guest_refusals} =
      Enum.reduce(candidates, {[], MapSet.new(), [], {preloads.source_ids, %{}}, []}, fn
        {update, ids, device_id},
        {acc, strong, overrides, {claimed_source_ids, guest_claims}, guest_refusals} ->
          {final_id, guest_refusal} =
            resolve_final_id(
              device_id,
              ids,
              canonical,
              %{preloads | source_ids: claimed_source_ids, guest_claims: guest_claims},
              unrevivable,
              actor
            )

          claimed_source_ids = SourceAuthorityGuard.claim(claimed_source_ids, ids, final_id)
          guest_claims = claim_guest(guest_claims, ids, final_id)

          guest_refusals =
            if guest_refusal, do: [guest_refusal | guest_refusals], else: guest_refusals

          strong =
            if Ids.has_strong_identifier?(ids), do: MapSet.put(strong, final_id), else: strong

          overrides =
            case source_overrides(ids, final_id, %{preloads | source_ids: claimed_source_ids}) do
              [] ->
                overrides

              overridden ->
                [
                  %{update: update, ids: ids, device_uid: final_id, overridden: overridden}
                  | overrides
                ]
            end

          {[{update, final_id} | acc], strong, overrides, {claimed_source_ids, guest_claims},
           guest_refusals}
      end)

    _ = SourceAuthorityGuard.record_overrides(Enum.reverse(overrides_rev))
    _ = record_guest_refusals(Enum.reverse(guest_refusals))

    {Enum.reverse(resolved_rev), strong}
  end

  defp resolve_one(update, ids, ip_map, preloads) do
    cond do
      Ids.service_device_id?(update.device_id) ->
        update.device_id

      device_id = reactivated_uid(ids, preloads.reactivated) ->
        device_id

      pinned = admitted_uid(update) ->
        reissued_uid(ids, preloads.reissued) || pinned

      device_id = strong_match(ids, preloads) ->
        device_id

      device_id = reissued_uid(ids, preloads.reissued) ->
        device_id

      device_id = operator_deleted_agent_match(ids, preloads) ->
        device_id

      Ids.serviceradar_uuid?(update.device_id) ->
        update.device_id

      Ids.has_strong_identifier?(ids) ->
        Ids.generate_deterministic_device_id(ids)

      true ->
        case weak_ip_match(ids, ip_map) do
          nil -> Ids.generate_deterministic_device_id(ids)
          device_id -> device_id
        end
    end
  end

  # The device an upstream admission decision (D15 AWX admission) settled for the update:
  # identifier and address matching, and the hardware-MAC sibling heal, never substitute another
  # device.
  defp admitted_uid(update) do
    case Map.get(update, :awx_admitted_uid) do
      uid when is_binary(uid) and uid != "" -> uid
      _ -> nil
    end
  end

  # The record a retired source-authoritative identifier the update carries was returned to: the
  # return is the decision, and the record holds the identifier again.
  defp reactivated_uid(_ids, reactivated) when map_size(reactivated) == 0, do: nil

  defp reactivated_uid(ids, reactivated) do
    Enum.find_value(SourceAuthorityGuard.update_source_ids(ids), fn {type, value} ->
      Map.get(reactivated, {type, value, ids.partition})
    end)
  end

  # The uid a retired source-authoritative identifier the update carries was re-issued to, when
  # no record without a history of the type matched first.
  defp reissued_uid(_ids, reissued) when map_size(reissued) == 0, do: nil

  defp reissued_uid(ids, reissued) do
    Enum.find_value(SourceAuthorityGuard.update_source_ids(ids), fn {type, value} ->
      case Map.get(reissued, {type, value, ids.partition}) do
        %{device_uid: device_uid} -> device_uid
        nil -> nil
      end
    end)
  end

  # An update carrying a re-issued identifier is moved off a record that held it, whichever
  # step resolved it there (a shared identifier, a merge survivor, the sibling heal): writing it
  # there would hand the record the identifier `SourceReactivation` judged it does not get back.
  defp away_from_holders(device_id, _ids, reissued) when map_size(reissued) == 0, do: device_id

  defp away_from_holders(device_id, ids, reissued) do
    Enum.find_value(SourceAuthorityGuard.update_source_ids(ids), device_id, fn {type, value} ->
      case Map.get(reissued, {type, value, ids.partition}) do
        %{device_uid: target, holders: holders} -> if device_id in holders, do: target
        nil -> nil
      end
    end)
  end

  # Reseeding prevents repeated withholding at the fence or collapse onto another
  # source's record. Ownership must include in-batch claims before they are persisted.
  # The batch tombstone and redirect contract lives in docs/docs/dire-identity-model.md.
  #
  # Returns the uid and, when the target would have gained a second hypervisor guest, the refusal
  # to record.
  defp resolve_final_id(device_id, ids, canonical, preloads, unrevivable, actor) do
    target =
      canonical
      |> Map.get(device_id, device_id)
      |> away_from_holders(ids, preloads.reissued)

    cond do
      SourceAuthorityGuard.carries_source_id?(ids) and
          (MapSet.member?(unrevivable, target) or
             (target != device_id and source_mismatch?(ids, target, preloads))) ->
        {reseed_uid(ids, device_id, canonical, unrevivable, preloads, actor), nil}

      refusal = guest_refusal(ids, target, preloads, actor) ->
        final = reseed_uid(ids, device_id, canonical, unrevivable, preloads, actor)
        {final, Map.put(refusal, :resolved_uid, final)}

      true ->
        {target, nil}
    end
  end

  defp reseed_uid(ids, device_id, canonical, unrevivable, preloads, actor) do
    derived = Ids.generate_deterministic_device_id(ids)

    start =
      if derived != device_id and not Map.has_key?(canonical, derived) and
           not MapSet.member?(unrevivable, derived) do
        derived
      else
        Ids.reseeded_device_id(derived)
      end

    step_reseeded_uid(start, ids, canonical, unrevivable, preloads, actor, 5)
  end

  defp step_reseeded_uid(uid, _ids, _canonical, _unrevivable, _preloads, _actor, 0), do: uid

  defp step_reseeded_uid(uid, ids, canonical, unrevivable, preloads, actor, depth) do
    if Map.has_key?(canonical, uid) or MapSet.member?(unrevivable, uid) or
         unrevivable_or_purged_merged?(uid, actor) or
         held_by_other_source?(ids, uid, preloads.source_ids, actor) or
         guest_refusal(ids, uid, preloads, actor) != nil do
      step_reseeded_uid(
        Ids.reseeded_device_id(uid),
        ids,
        canonical,
        unrevivable,
        preloads,
        actor,
        depth - 1
      )
    else
      uid
    end
  end

  # -- distinct hypervisor guests ----------------------------------------------

  # The v3 guest reference an update names, or nil.
  defp guest_ref(ids) do
    value = Ids.ids_get(ids, :integration_id)
    if GuestIdentityGuard.v3_guest_ref?(value), do: value
  end

  # The live guests of every record an update naming a guest may resolve to: its candidate and
  # the survivor a tombstoned candidate redirects to.
  defp preload_guest_refs(candidates, canonical, actor) do
    candidates
    |> Enum.flat_map(fn {_update, ids, device_id} ->
      if guest_ref(ids), do: [device_id, Map.get(canonical, device_id)], else: []
    end)
    |> Enum.filter(&is_binary/1)
    |> Enum.uniq()
    |> GuestIdentityGuard.held_v3_refs(actor)
  end

  # The refusal when `uid` would gain a second guest from the update: the guests it holds, read
  # with the ones earlier updates of the batch claimed on it.
  defp guest_refusal(ids, uid, preloads, actor) do
    with ref when is_binary(ref) <- guest_ref(ids),
         held = held_guests(uid, preloads, actor),
         [_ | _] <- GuestIdentityGuard.added_guests(MapSet.to_list(held), [ref]) do
      %{guest_identity: ref, device_uid: uid, held: Enum.sort(held)}
    else
      _ -> nil
    end
  end

  defp held_guests(uid, preloads, actor) do
    held =
      case Map.fetch(preloads.guests, uid) do
        {:ok, held} -> held
        :error -> [uid] |> GuestIdentityGuard.held_v3_refs(actor) |> Map.get(uid, MapSet.new())
      end

    MapSet.union(held, Map.get(preloads.guest_claims, uid, MapSet.new()))
  end

  defp claim_guest(claims, ids, uid) do
    case guest_ref(ids) do
      nil -> claims
      ref -> Map.update(claims, uid, MapSet.new([ref]), &MapSet.put(&1, ref))
    end
  end

  defp record_guest_refusals([]), do: :ok

  defp record_guest_refusals(refusals) do
    refusals
    |> Enum.uniq_by(&{&1.device_uid, &1.resolved_uid})
    |> Enum.map(fn refusal ->
      Logger.info(
        "BatchResolver: #{refusal.guest_identity} not resolved onto #{refusal.device_uid}, " <>
          "which holds #{inspect(refusal.held)}; resolved to #{refusal.resolved_uid}"
      )

      :telemetry.execute(
        [:serviceradar, :inventory, :guest_identity, :resolution_refused],
        %{count: 1},
        %{device_uid: refusal.device_uid, resolved_uid: refusal.resolved_uid}
      )

      %{
        kind: :guard_block,
        reason: "distinct_guest_identity",
        device_uids: Enum.sort([refusal.device_uid, refusal.resolved_uid]),
        source: "sync_ingestor",
        evidence: %{
          "guest_identity" => refusal.guest_identity,
          "device_uid" => refusal.device_uid,
          "device_guest_identities" => refusal.held,
          "resolved_uid" => refusal.resolved_uid
        }
      }
    end)
    |> DecisionLog.record_many()
  end

  defp held_by_other_source?(ids, uid, claimed_source_ids, actor) do
    SourceAuthorityGuard.source_mismatch?(
      ids,
      uid,
      Map.merge(
        SourceAuthorityGuard.held_source_ids([uid], actor),
        Map.take(claimed_source_ids, [uid]),
        fn _uid, held, claimed -> MapSet.union(held, claimed) end
      )
    )
  end

  defp unrevivable_or_purged_merged?(uid, actor) do
    unrevivable_ids([uid], ["merged" | Device.retained_reasons()], actor) != [] or
      purged_merged_ids([uid], actor) != []
  end

  defp unrevivable_source_targets(candidates, canonical, reissued, actor) do
    targets =
      candidates
      |> Enum.flat_map(fn {_update, ids, device_id} ->
        if SourceAuthorityGuard.carries_source_id?(ids) do
          target =
            canonical
            |> Map.get(device_id, device_id)
            |> away_from_holders(ids, reissued)

          [device_id, target]
        else
          []
        end
      end)
      |> Enum.filter(&Ids.serviceradar_uuid?/1)
      |> Enum.uniq()

    # An operator's deletion covers the source id it was made on. The update stays on that
    # tombstone, where the identity fence withholds it, instead of getting a new record.
    reasons = ["merged" | Device.retained_reasons() -- Device.operator_delete_reasons()]

    MapSet.new(unrevivable_ids(targets, reasons, actor))
  end

  defp unrevivable_ids([], _reasons, _actor), do: []

  defp unrevivable_ids(candidate_ids, reasons, actor) do
    query_opts = if actor, do: [actor: actor], else: []

    Device
    |> Ash.Query.for_read(:read, %{include_deleted: true})
    |> Ash.Query.filter(
      uid in ^candidate_ids and not is_nil(deleted_at) and deleted_reason in ^reasons
    )
    |> Ash.Query.select([:uid])
    |> Page.stream!(query_opts)
    |> Enum.map(& &1.uid)
  rescue
    e ->
      Logger.warning("BatchResolver: unrevivable tombstone check failed: #{inspect(e)}")
      reraise e, __STACKTRACE__
  end

  # Maps tombstoned or purged-after-merge candidate IDs to their canonical
  # survivors. Live and never-seen IDs are absent from the map (callers keep
  # the candidate).
  defp canonical_mapping(candidates, actor) do
    candidate_ids =
      candidates
      |> Enum.map(fn {_u, _ids, device_id} -> device_id end)
      |> Enum.filter(&Ids.serviceradar_uuid?/1)
      |> Enum.uniq()

    followed = tombstoned_ids(candidate_ids, actor) ++ purged_merged_ids(candidate_ids, actor)

    Map.new(followed, fn device_id ->
      {device_id, Resolver.follow_canonical_device_id(device_id, actor)}
    end)
  end

  # Candidates with no device row at all that a merge_audit row names as merged
  # away: the tombstone was purged after retention (or the merge predates
  # tombstoning), and merge_audit outlived it. Resolver.follow_canonical_device_id/2
  # decides whether the merge still redirects (an unmerge may have reversed it).
  # Brand-new ids have no merge row, so they cost only the two bulk reads here.
  @doc false
  def purged_merged_ids([], _actor), do: []

  def purged_merged_ids(candidate_ids, actor) do
    query_opts = if actor, do: [actor: actor], else: []

    existing =
      Device
      |> Ash.Query.for_read(:read, %{include_deleted: true})
      |> Ash.Query.filter(uid in ^candidate_ids)
      |> Ash.Query.select([:uid])
      |> Page.stream!(query_opts)
      |> MapSet.new(& &1.uid)

    case Enum.reject(candidate_ids, &MapSet.member?(existing, &1)) do
      [] ->
        []

      absent ->
        MergeAudit
        |> Ash.Query.filter(from_device_id in ^absent and (is_nil(reason) or reason != "unmerge"))
        |> Ash.Query.select([:from_device_id])
        |> Ash.read!(query_opts)
        |> Enum.map(& &1.from_device_id)
        |> Enum.uniq()
    end
  rescue
    e ->
      Logger.warning("BatchResolver: purged-merge check failed: #{inspect(e)}")
      reraise e, __STACKTRACE__
  end

  @doc false
  def tombstoned_ids([], _actor), do: []

  def tombstoned_ids(candidate_ids, actor) do
    query_opts = if actor, do: [actor: actor], else: []

    Device
    |> Ash.Query.for_read(:read, %{include_deleted: true})
    |> Ash.Query.filter(uid in ^candidate_ids and not is_nil(deleted_at))
    |> Ash.Query.select([:uid])
    |> Page.stream!(query_opts)
    |> Enum.map(& &1.uid)
  rescue
    e ->
      Logger.warning("BatchResolver: tombstone check failed: #{inspect(e)}")
      reraise e, __STACKTRACE__
  end

  defp strong_match(ids, preloads) do
    %{identifiers: identifier_map, trusted: trusted, canonical_macs: canonical_macs} = preloads
    incoming_macs = incoming_universal_macs(ids)

    Enum.find_value(Ids.identifier_priority(), fn id_type ->
      id_type
      |> Ids.get_identifier_values(ids)
      |> Enum.find_value(fn value ->
        case Map.get(identifier_map, {id_type, value, ids.partition}) do
          nil when id_type == :mac ->
            sibling = hardware_mac_sibling_match(value, ids, identifier_map)

            if is_binary(sibling) and not source_mismatch?(ids, sibling, preloads) and
                 not retained_non_source_match?(id_type, ids, sibling, preloads),
               do: sibling

          nil ->
            nil

          device_id ->
            cond do
              # The update's source-authoritative identifier decides: a record
              # holding a different one is not a match, whatever it shares.
              source_mismatch?(ids, device_id, preloads) ->
                nil

              # A retained tombstone (`Device.retained_reasons/0`) never
              # redirects and is withheld at the identity fence, so a
              # source-authoritative update never attaches to one through a
              # non-source identifier.
              retained_non_source_match?(id_type, ids, device_id, preloads) ->
                nil

              # agent_id keeps its existing trusted-match gate.
              id_type == :agent_id ->
                if trusted_agent_match?(trusted, value, device_id), do: device_id

              # A direct MAC match is self-consistent when it is the canonical
              # device's current primary MAC. Armis also reports historical
              # MACs; if a typed ID is new and only a historical MAC matches,
              # the typed ID must win and resolve to its own deterministic UID.
              id_type == :mac ->
                if ids.armis_id not in [nil, ""] and
                     historical_mac_veto?(canonical_macs, device_id, incoming_macs) do
                  emit_distinct_mac_veto(:mac, value, device_id, incoming_macs, canonical_macs)
                  nil
                else
                  device_id
                end

              # Non-MAC strong identifiers (armis/integration/netbox) are the
              # over-merge vector: refuse to attach an incoming record carrying
              # its own distinct hardware MAC onto a canonical whose hardware
              # MAC set is disjoint. Returning nil here falls through to a NEW
              # deterministic per-device UID in resolve_one/6.
              distinct_mac_veto?(canonical_macs, device_id, incoming_macs) ->
                emit_distinct_mac_veto(id_type, value, device_id, incoming_macs, canonical_macs)
                nil

              true ->
                device_id
            end
        end
      end)
    end)
  end

  defp retained_non_source_match?(id_type, ids, device_id, preloads) do
    SourceAuthorityGuard.carries_source_id?(ids) and
      id_type not in SourceAuthorityGuard.source_identifier_types() and
      MapSet.member?(Map.get(preloads, :retained, MapSet.new()), device_id)
  end

  defp source_mismatch?(ids, device_id, preloads),
    do: SourceAuthorityGuard.source_mismatch?(ids, device_id, preloads.source_ids)

  # The records this update's identifiers resolve to that hold a different
  # source-authoritative identifier: the matches the source-authoritative
  # identifier overrode. Checked over every identifier, not only the one that
  # decided, so a record keeps being reported while it shares identifiers with
  # the update.
  defp source_overrides(_ids, _final_id, preloads) when map_size(preloads.source_ids) == 0, do: []

  defp source_overrides(ids, final_id, preloads) do
    for id_type <- Ids.identifier_priority(),
        value <- Ids.get_identifier_values(id_type, ids),
        device_id <- identifier_owners(id_type, value, ids, preloads.identifiers),
        device_id != final_id,
        source_mismatch?(ids, device_id, preloads) do
      %{
        device_uid: device_id,
        identifier_type: id_type,
        identifier_value: value,
        source_ids: SourceAuthorityGuard.scoped_source_ids(preloads.source_ids, device_id, ids)
      }
    end
  end

  # The devices an identifier value names, including a MAC's hardware sibling
  # owner, which the sibling merge can combine with the resolved device.
  defp identifier_owners(id_type, value, ids, identifier_map) do
    owners = [Map.get(identifier_map, {id_type, value, ids.partition})]

    owners =
      if id_type == :mac,
        do: [hardware_mac_sibling_match(value, ids, identifier_map) | owners],
        else: owners

    owners |> Enum.filter(&is_binary/1) |> Enum.uniq()
  end

  # The set of UNIVERSALLY-administered (globally-unique, hardware-anchor) MACs
  # carried by the incoming record. Locally-administered MACs (virtual NICs,
  # Docker, overlay networks) are excluded — they are not hardware anchors and
  # must never drive a device split, exactly as DuplicateSweep/MergePolicy
  # already treat them.
  defp incoming_universal_macs(ids) do
    :mac
    |> Ids.get_identifier_values(ids)
    |> universal_macs()
  end

  # Atomic, universally-administered (hardware-anchor) MACs from a list of raw
  # identifier values. The hardware-identity unit is defined once in
  # `Identity.Mac.universal_macs/1` (blob rows normalized to atomic MACs first so
  # the incoming and canonical sides compare on the same atomic basis, then
  # locally-administered NICs dropped) and reused by the un-merge remediation so
  # detection provably cannot drift from this veto.
  defp universal_macs(values), do: Mac.universal_macs(values)

  # Behavioral distinct-hardware veto. Fires ONLY when (a) the matched canonical
  # already holds >=1 universally-administered MAC, AND (b) the incoming record
  # carries >=1 universally-administered MAC, AND (c) the two sets are DISJOINT.
  # Same-device re-observation always shares >=1 MAC (or carries none / only
  # locally-administered) -> not disjoint or one side empty -> no veto.
  defp distinct_mac_veto?(canonical_macs, device_id, incoming_macs) do
    existing = canonical_mac_set(canonical_macs, device_id)
    Mac.distinct_hardware?(existing, incoming_macs)
  end

  defp historical_mac_veto?(canonical_macs, device_id, incoming_macs) do
    primary = canonical_primary_mac_set(canonical_macs, device_id)

    MapSet.size(primary) > 0 and
      MapSet.size(incoming_macs) > 0 and
      MapSet.disjoint?(primary, incoming_macs)
  end

  defp canonical_mac_set(canonical_macs, device_id) do
    canonical_macs
    |> Map.get(device_id, %{})
    |> Map.get(:all, MapSet.new())
  end

  defp canonical_primary_mac_set(canonical_macs, device_id) do
    canonical_macs
    |> Map.get(device_id, %{})
    |> Map.get(:primary, MapSet.new())
  end

  defp emit_distinct_mac_veto(id_type, value, device_id, incoming_macs, canonical_macs) do
    existing = canonical_mac_set(canonical_macs, device_id)

    Logger.info(
      "BatchResolver: distinct-MAC veto — refusing #{id_type}=#{value} attach onto " <>
        "#{device_id} (canonical universal MACs #{inspect(MapSet.to_list(existing))} disjoint " <>
        "from incoming #{inspect(MapSet.to_list(incoming_macs))}); splitting to a new device"
    )

    :telemetry.execute(
      [:serviceradar, :identity_reconciler, :resolve, :distinct_mac_veto],
      %{count: 1},
      %{
        identifier_type: id_type,
        identifier_value: value,
        canonical_device_id: device_id,
        incoming_mac_count: MapSet.size(incoming_macs),
        canonical_mac_count: MapSet.size(existing)
      }
    )

    :ok
  end

  defp weak_ip_match(ids, ip_map) do
    case ids.ip do
      ip when is_binary(ip) and ip != "" -> Map.get(ip_map, ip)
      _ -> nil
    end
  end

  # First-sighting attach: the incoming MAC is new, but its IEEE LAA/UAA
  # sibling is already registered. Resolve onto that device so SNMP F6
  # never mints a second farm01 next to UniFi F4.
  defp hardware_mac_sibling_match(mac, ids, identifier_map) do
    case Mac.hardware_mac_sibling(mac) do
      nil ->
        nil

      sibling ->
        Map.get(identifier_map, {:mac, sibling, ids.partition})
    end
  end

  defp heal_hardware_mac_siblings(candidates, preloads, actor) do
    Enum.map(candidates, fn {update, ids, device_id} ->
      if admitted_uid(update) do
        {update, ids, device_id}
      else
        {update, ids, maybe_merge_hardware_mac_sibling(device_id, ids, preloads, actor)}
      end
    end)
  end

  defp maybe_merge_hardware_mac_sibling(device_id, ids, preloads, actor) do
    :mac
    |> Ids.get_identifier_values(ids)
    |> Enum.reduce(device_id, fn mac, acc ->
      merge_loaded_hardware_mac_sibling(acc, mac, ids, preloads, actor)
    end)
  end

  defp merge_loaded_hardware_mac_sibling(device_id, mac, ids, preloads, actor) do
    sibling = Mac.hardware_mac_sibling(mac)
    other_id = sibling && Map.get(preloads.identifiers, {:mac, sibling, ids.partition})

    if is_binary(other_id) and other_id != device_id and
         not source_mismatch?(ids, other_id, preloads) do
      {from_id, to_id} =
        if Mac.locally_administered_mac?(mac) do
          {device_id, other_id}
        else
          {other_id, device_id}
        end

      case MergeEngine.merge_devices(from_id, to_id,
             actor: actor,
             reason: "hardware_mac_sibling",
             details: %{
               source: "batch_resolver",
               mac: mac,
               sibling_mac: sibling
             }
           ) do
        :ok -> to_id
        _ -> device_id
      end
    else
      device_id
    end
  end

  @doc """
  `identifiers` without the `agent_id` entries `resolve_batch/3` refuses to follow
  for these updates: the device is deleted, or bound to a different agent.

  For a caller that must know whether an update names a device BEFORE it is
  resolved. `resolve_batch/3` answers a refused match by minting a uid, so an
  identifier row alone does not mean the update will land on its device.
  """
  @spec trusted_identifiers([{map(), Ids.strong_identifiers()}], identifiers, term()) ::
          identifiers
        when identifiers: %{lookup_key() => String.t()}
  def trusted_identifiers(updates_with_ids, identifiers, actor) do
    trusted = preload_agent_trust(updates_with_ids, %{identifiers: identifiers}, actor)

    if trusted == %{} do
      identifiers
    else
      Map.filter(identifiers, fn
        {{:agent_id, agent_id, _partition}, device_id} ->
          trusted_agent_match?(trusted, agent_id, device_id)

        _other ->
          true
      end)
    end
  end

  # Bulk-load device rows referenced by agent_id identifier matches so the
  # trusted-match check (device must be live and not bound to a different
  # agent) does not issue one query per update.
  @doc false
  def preload_agent_trust(updates_with_ids, lookups, actor) do
    candidate_ids =
      updates_with_ids
      |> Enum.flat_map(fn {_update, ids} ->
        case Ids.get_identifier_values(:agent_id, ids) do
          [] ->
            []

          values ->
            Enum.flat_map(values, fn value ->
              case Map.get(lookups.identifiers, {:agent_id, value, ids.partition}) do
                nil -> []
                device_id -> [device_id]
              end
            end)
        end
      end)
      |> Enum.uniq()

    if candidate_ids == [] do
      %{}
    else
      query_opts = if actor, do: [actor: actor], else: []

      Device
      |> Ash.Query.for_read(:read, %{include_deleted: true})
      |> Ash.Query.filter(uid in ^candidate_ids)
      |> Ash.Query.select([:uid, :agent_id, :deleted_at, :deleted_reason])
      |> Page.stream!(query_opts)
      |> Map.new(fn d ->
        {d.uid,
         %{
           agent_id: d.agent_id,
           deleted?: !is_nil(d.deleted_at),
           operator_deleted?: Device.operator_deleted?(d)
         }}
      end)
    end
  rescue
    e ->
      Logger.warning("BatchResolver: agent trust preload failed: #{inspect(e)}")
      reraise e, __STACKTRACE__
  end

  # Bulk-load the universally-administered MAC set already held by each
  # candidate canonical reachable via a NON-MAC strong identifier
  # (armis_device_id / integration_id / netbox_device_id) in this batch.
  # Armis updates also preload the current primary MAC for devices reachable
  # through a MAC lookup. Armis carries historical MACs, so a newly-seen typed
  # Armis ID must not attach to a different device merely because one of its
  # historical MACs is present on that device.
  @doc false
  def preload_canonical_macs(updates_with_ids, lookups, actor) do
    candidate_ids =
      updates_with_ids
      |> Enum.flat_map(fn {_update, ids} ->
        non_mac_matches =
          for id_type <- @non_mac_strong_identifiers,
              value <- Ids.get_identifier_values(id_type, ids),
              device_id = Map.get(lookups.identifiers, {id_type, value, ids.partition}),
              not is_nil(device_id),
              do: device_id

        mac_matches =
          if ids.armis_id in [nil, ""] do
            []
          else
            for value <- Ids.get_identifier_values(:mac, ids),
                device_id = Map.get(lookups.identifiers, {:mac, value, ids.partition}),
                not is_nil(device_id),
                do: device_id
          end

        non_mac_matches ++ mac_matches
      end)
      |> Enum.uniq()

    if candidate_ids == [] do
      %{}
    else
      query_opts = if actor, do: [actor: actor], else: []

      identifier_macs =
        DeviceIdentifier
        |> Ash.Query.filter(device_id in ^candidate_ids and identifier_type == :mac)
        |> Ash.Query.select([:device_id, :identifier_value])
        |> Page.stream!(query_opts)
        |> Enum.group_by(& &1.device_id, & &1.identifier_value)
        |> Map.new(fn {device_id, macs} -> {device_id, universal_macs(macs)} end)

      # A soft delete leaves the identifier rows in place, and an empty primary
      # set disables `historical_mac_veto?/3`, so the read must include tombstones
      # like the other two preloads in this function.
      primary_macs =
        Device
        |> Ash.Query.for_read(:read, %{include_deleted: true})
        |> Ash.Query.filter(uid in ^candidate_ids)
        |> Ash.Query.select([:uid, :mac])
        |> Page.stream!(query_opts)
        |> Map.new(fn device ->
          {device.uid, universal_macs(List.wrap(device.mac))}
        end)

      Map.new(candidate_ids, fn device_id ->
        {device_id,
         %{
           all: Map.get(identifier_macs, device_id, MapSet.new()),
           primary: Map.get(primary_macs, device_id, MapSet.new())
         }}
      end)
    end
  rescue
    e ->
      Logger.warning("BatchResolver: canonical MAC preload failed: #{inspect(e)}")
      reraise e, __STACKTRACE__
  end

  # Bulk-load the source-authoritative identifiers held by every device an
  # update carrying one could match, so `strong_match/2` can refuse a record
  # holding a different one without a per-update query.
  @doc false
  def preload_source_ids(updates_with_ids, lookups, actor) do
    updates_with_ids
    |> Enum.flat_map(fn {_update, ids} ->
      if SourceAuthorityGuard.carries_source_id?(ids) do
        for id_type <- Ids.identifier_priority(),
            value <- Ids.get_identifier_values(id_type, ids),
            device_id <- identifier_owners(id_type, value, ids, lookups.identifiers),
            do: device_id
      else
        []
      end
    end)
    |> SourceAuthorityGuard.held_source_ids(actor)
  rescue
    e ->
      Logger.warning("BatchResolver: source identifier preload failed: #{inspect(e)}")
      reraise e, __STACKTRACE__
  end

  # Bulk-load retained tombstones (`Device.retained_reasons/0`) reachable via
  # non-source identifiers on updates carrying a source-authoritative
  # identifier, so `strong_match/2` refuses to attach a live source record onto
  # a retained tombstone that the identity fence will withhold.
  @doc false
  def preload_retained(updates_with_ids, lookups, actor) do
    candidate_ids =
      updates_with_ids
      |> Enum.flat_map(fn {_update, ids} ->
        if SourceAuthorityGuard.carries_source_id?(ids) do
          for id_type <- Ids.identifier_priority(),
              id_type not in SourceAuthorityGuard.source_identifier_types(),
              value <- Ids.get_identifier_values(id_type, ids),
              device_id <- identifier_owners(id_type, value, ids, lookups.identifiers),
              do: device_id
        else
          []
        end
      end)
      |> Enum.uniq()

    if candidate_ids == [] do
      MapSet.new()
    else
      query_opts = if actor, do: [actor: actor], else: []
      reasons = Device.retained_reasons()

      Device
      |> Ash.Query.for_read(:read, %{include_deleted: true})
      |> Ash.Query.filter(
        uid in ^candidate_ids and not is_nil(deleted_at) and deleted_reason in ^reasons
      )
      |> Ash.Query.select([:uid])
      |> Page.stream!(query_opts)
      |> MapSet.new(& &1.uid)
    end
  rescue
    e ->
      Logger.warning("BatchResolver: retained tombstone preload failed: #{inspect(e)}")
      reraise e, __STACKTRACE__
  end

  # `Resolver.operator_deleted_agent_holder/2` for a batch.
  defp operator_deleted_agent_match(ids, %{identifiers: identifiers, trusted: trusted}) do
    if not SourceAuthorityGuard.carries_source_id?(ids) do
      :agent_id
      |> Ids.get_identifier_values(ids)
      |> Enum.map(&Map.get(identifiers, {:agent_id, &1, ids.partition}))
      |> Enum.find(&match?(%{operator_deleted?: true}, Map.get(trusted, &1)))
    end
  end

  defp trusted_agent_match?(trusted, agent_id, device_id) do
    case Map.get(trusted, device_id) do
      nil ->
        true

      %{deleted?: true} ->
        false

      %{agent_id: existing} ->
        existing = existing |> to_string() |> String.trim()
        existing == "" or existing == agent_id
    end
  end
end
