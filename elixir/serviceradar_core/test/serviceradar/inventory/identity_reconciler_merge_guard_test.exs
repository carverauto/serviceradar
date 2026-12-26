defmodule ServiceRadar.Inventory.IdentityReconcilerMergeGuardTest do
  @moduledoc """
  Integration coverage for merge stability guards:

  - distinct agent identities veto any automatic merge (including IP-alias
    driven merges), and the conflicting alias is invalidated
  - a device pair that merged within the cooldown window is not re-merged
    (oscillation breaker), in either direction
  - merged-away device IDs resolve to their canonical survivor instead of
    being resurrected
  """

  use ServiceRadar.DataCase, async: false

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Automation.Ansible.AutomationExecution
  alias ServiceRadar.Automation.Ansible.AutomationExecutionTarget
  alias ServiceRadar.Automation.Ansible.AutomationOperation
  alias ServiceRadar.Identity.DeviceAliasState
  alias ServiceRadar.Infrastructure.Agent
  alias ServiceRadar.Inventory.Device
  alias ServiceRadar.Inventory.DeviceCleanupWorker
  alias ServiceRadar.Inventory.DeviceIdentifier
  alias ServiceRadar.Inventory.IdentityDecision
  alias ServiceRadar.Inventory.IdentityReconciler
  alias ServiceRadar.Inventory.MergeAudit
  alias ServiceRadar.Inventory.SyncIngestor
  alias ServiceRadar.Repo
  alias ServiceRadar.TestSupport
  alias ServiceRadar.TestSupport.CredentialIntegrationFixtures
  alias ServiceRadar.TestSupport.IdentifierArchiveFixtures

  require Ash.Query

  @moduletag :integration

  setup_all do
    TestSupport.start_core!()
    :ok
  end

  setup do
    actor = SystemActor.system(:identity_reconciler_merge_guard_test)
    handler_id = "merge-guard-test-#{System.unique_integer([:positive])}"

    :ok =
      :telemetry.attach_many(
        handler_id,
        [
          [:serviceradar, :identity_reconciler, :merge, :guard_blocked],
          [:serviceradar, :identity_reconciler, :alias, :invalidated],
          [:serviceradar, :identity_reconciler, :agent_link, :reassign_blocked]
        ],
        fn event, measurements, metadata, pid ->
          send(pid, {:telemetry_event, event, measurements, metadata})
        end,
        self()
      )

    on_exit(fn -> :telemetry.detach(handler_id) end)

    {:ok, actor: actor}
  end

  describe "distinct agent identity guard" do
    test "blocks merging two devices bound to different agents", %{actor: actor} do
      {:ok, device_a} = create_device(actor, "guard-host-a")
      {:ok, device_b} = create_device(actor, "guard-host-b")

      {:ok, _} = register_identifier(actor, device_a.uid, :agent_id, unique("agent-a"))
      {:ok, _} = register_identifier(actor, device_b.uid, :agent_id, unique("agent-b"))

      assert {:error, {:merge_blocked, :distinct_agent_identity}} =
               IdentityReconciler.merge_devices(device_a.uid, device_b.uid,
                 actor: actor,
                 reason: "ip_alias_conflict"
               )

      assert_received {:telemetry_event,
                       [:serviceradar, :identity_reconciler, :merge, :guard_blocked], %{count: 1},
                       %{guard: :distinct_agent_identity}}

      assert {:ok, %Device{deleted_at: nil}} =
               Device.get_by_uid(device_a.uid, false, actor: actor)

      assert {:ok, %Device{deleted_at: nil}} =
               Device.get_by_uid(device_b.uid, false, actor: actor)
    end

    test "manual merges bypass the guard", %{actor: actor} do
      {:ok, device_a} = create_device(actor, "manual-host-a")
      {:ok, device_b} = create_device(actor, "manual-host-b")

      {:ok, _} = register_identifier(actor, device_a.uid, :agent_id, unique("agent-ma"))
      {:ok, _} = register_identifier(actor, device_b.uid, :agent_id, unique("agent-mb"))

      assert :ok =
               IdentityReconciler.merge_devices(device_a.uid, device_b.uid,
                 actor: actor,
                 reason: "manual_merge"
               )
    end

    test "resolution invalidates a confirmed alias that conflicts with agent identity",
         %{actor: actor} do
      agent_a = unique("agent-alias-a")
      agent_b = unique("agent-alias-b")
      ip = unique_ip()

      {:ok, alias_owner} = create_device(actor, "alias-owner")
      {:ok, updating_device} = create_device(actor, "alias-updater")

      {:ok, _} = register_identifier(actor, alias_owner.uid, :agent_id, agent_a)
      {:ok, _} = register_identifier(actor, updating_device.uid, :agent_id, agent_b)

      {:ok, alias_state} = create_confirmed_alias(actor, alias_owner.uid, ip)

      # An update for the OTHER agent arriving from the aliased IP must not
      # merge the two agent devices; it must stale the poisoned alias.
      assert {:ok, resolved} =
               IdentityReconciler.resolve_device_id(
                 %{
                   device_id: nil,
                   ip: ip,
                   mac: nil,
                   partition: "default",
                   metadata: %{"agent_id" => agent_b}
                 },
                 actor: actor
               )

      assert resolved == updating_device.uid

      assert {:ok, %Device{deleted_at: nil}} =
               Device.get_by_uid(alias_owner.uid, false, actor: actor)

      assert_received {:telemetry_event,
                       [:serviceradar, :identity_reconciler, :alias, :invalidated], _,
                       %{alias_ip: ^ip}}

      assert {:ok, %DeviceAliasState{state: :stale}} = Ash.get(DeviceAliasState, alias_state.id)
    end

    test "resolution invalidates a confirmed alias across distinct MAC identity",
         %{actor: actor} do
      mac_a = unique_mac()
      mac_b = unique_mac()
      ip = unique_ip()

      {:ok, alias_owner} = create_device(actor, "alias-owner-mac")
      {:ok, updating_device} = create_device(actor, "alias-updater-mac")

      {:ok, _} = register_identifier(actor, alias_owner.uid, :mac, mac_a)
      {:ok, _} = register_identifier(actor, updating_device.uid, :mac, mac_b)

      {:ok, alias_state} = create_confirmed_alias(actor, alias_owner.uid, ip)

      # A recycled IP must never merge two devices on distinct hardware
      # (different MACs) — the network-agnostic tell of pod/DHCP churn. The
      # poisoned alias is staled instead of merging the two devices.
      assert {:ok, resolved} =
               IdentityReconciler.resolve_device_id(
                 %{
                   device_id: nil,
                   ip: ip,
                   mac: mac_b,
                   partition: "default",
                   metadata: %{}
                 },
                 actor: actor
               )

      assert resolved == updating_device.uid

      assert {:ok, %Device{deleted_at: nil}} =
               Device.get_by_uid(alias_owner.uid, false, actor: actor)

      assert {:ok, %DeviceAliasState{state: :stale}} = Ash.get(DeviceAliasState, alias_state.id)
    end

    # #4610: a device identified by something other than a MAC (here a source-authoritative id,
    # as an Armis record that reports no MAC) used to count as "not distinct" and was merged into
    # whichever device later checked in from its old address.
    test "resolution never merges an identified alias owner that registered no MAC",
         %{actor: actor} do
      mac_b = unique_mac()
      ip = unique_ip()

      {:ok, alias_owner} = create_device(actor, "alias-owner-src")
      {:ok, updating_device} = create_device(actor, "alias-updater-src")

      {:ok, _} = register_identifier(actor, alias_owner.uid, :armis_device_id, unique("armis"))
      {:ok, _} = register_identifier(actor, updating_device.uid, :mac, mac_b)

      {:ok, alias_state} = create_confirmed_alias(actor, alias_owner.uid, ip)

      assert {:ok, resolved} =
               IdentityReconciler.resolve_device_id(
                 %{device_id: nil, ip: ip, mac: mac_b, partition: "default", metadata: %{}},
                 actor: actor
               )

      assert resolved == updating_device.uid

      assert {:ok, %Device{deleted_at: nil}} =
               Device.get_by_uid(alias_owner.uid, false, actor: actor)

      assert {:ok, []} =
               MergeAudit
               |> Ash.Query.filter(from_device_id == ^alias_owner.uid)
               |> Ash.read(actor: actor)

      assert_received {:telemetry_event,
                       [:serviceradar, :identity_reconciler, :alias, :invalidated], _,
                       %{alias_ip: ^ip}}

      assert {:ok, %DeviceAliasState{state: :stale}} = Ash.get(DeviceAliasState, alias_state.id)
    end

    # An address is evidence, not identity: a holder with no identifiers of its own is left
    # alone rather than folded into the device that was just resolved.
    test "resolution leaves an address-only alias owner alone", %{actor: actor} do
      mac_b = unique_mac()
      ip = unique_ip()

      {:ok, alias_owner} = create_device(actor, "alias-owner-bare")
      {:ok, updating_device} = create_device(actor, "alias-updater-bare")

      {:ok, _} = register_identifier(actor, updating_device.uid, :mac, mac_b)

      {:ok, alias_state} = create_confirmed_alias(actor, alias_owner.uid, ip)

      assert {:ok, resolved} =
               IdentityReconciler.resolve_device_id(
                 %{device_id: nil, ip: ip, mac: mac_b, partition: "default", metadata: %{}},
                 actor: actor
               )

      assert resolved == updating_device.uid

      assert {:ok, %Device{deleted_at: nil}} =
               Device.get_by_uid(alias_owner.uid, false, actor: actor)

      assert {:ok, []} =
               MergeAudit
               |> Ash.Query.filter(from_device_id == ^alias_owner.uid)
               |> Ash.read(actor: actor)

      assert {:ok, %DeviceAliasState{state: :confirmed}} =
               Ash.get(DeviceAliasState, alias_state.id)
    end
  end

  # Each record of the guest guard is a guest of one invented Proxmox cluster, named by its v3
  # reference. The integration and controller are fresh per test.
  describe "distinct guest identity guard" do
    setup do
      {:ok, integration: Ecto.UUID.generate(), controller: Ecto.UUID.generate()}
    end

    # A record that absorbed two guests holds their references. Before the guard, each of four
    # further guests of the cluster merged into it on the guest's network evidence.
    test "a record holding other guests absorbs no guest with another VMID", ctx do
      %{actor: actor} = ctx
      {:ok, survivor} = create_device(actor, "guest-survivor")
      {:ok, _} = register_identifier(actor, survivor.uid, :integration_id, guest_ref(ctx, 101))
      {:ok, _} = register_identifier(actor, survivor.uid, :integration_id, guest_ref(ctx, 102))

      guests =
        for vmid <- [136, 114, 137, 107] do
          {:ok, guest} = create_device(actor, "guest-#{vmid}")
          {:ok, _} = register_identifier(actor, guest.uid, :integration_id, guest_ref(ctx, vmid))
          {guest, vmid}
        end

      for {guest, vmid} <- guests do
        assert {:error, {:merge_blocked, :distinct_guest_identity}} =
                 IdentityReconciler.merge_devices(guest.uid, survivor.uid,
                   actor: actor,
                   reason: "hypervisor_guest_network_match",
                   details: %{
                     "guest_provider_ref" => guest_ref(ctx, vmid),
                     "hypervisor_vmid" => vmid
                   }
                 )

        assert_received {:telemetry_event,
                         [:serviceradar, :identity_reconciler, :merge, :guard_blocked], _,
                         %{guard: :distinct_guest_identity}}

        assert {:ok, %Device{deleted_at: nil}} = Device.get_by_uid(guest.uid, false, actor: actor)
        assert guest_refs(guest.uid) == [guest_ref(ctx, vmid)]
      end

      assert guest_refs(survivor.uid) == Enum.sort([guest_ref(ctx, 101), guest_ref(ctx, 102)])

      {guest, vmid} = hd(guests)

      assert %IdentityDecision{source: "hypervisor_guest_network_match", evidence: evidence} =
               guard_decision([guest.uid, survivor.uid], "distinct_guest_identity")

      assert evidence["guard_evidence"] == %{
               "generation" => "proxmox_v3",
               "from_guest_identities" => [guest_ref(ctx, vmid)],
               "to_guest_identities" => guest_refs(survivor.uid)
             }

      # An operator's merge is not refused.
      assert :ok =
               IdentityReconciler.merge_devices(guest.uid, survivor.uid,
                 actor: actor,
                 reason: "manual_merge"
               )
    end

    # A migration between nodes keeps the VMID and the cluster, so the guest keeps its reference.
    test "a guest seen again under its reference merges", ctx do
      %{actor: actor} = ctx
      {:ok, earlier} = create_device(actor, "guest-earlier")
      {:ok, later} = create_device(actor, "guest-later")
      ref = guest_ref(ctx, 136)
      {:ok, _} = register_identifier(actor, earlier.uid, :integration_id, ref, unique("p"))
      {:ok, _} = register_identifier(actor, later.uid, :integration_id, ref)

      assert :ok =
               IdentityReconciler.merge_devices(earlier.uid, later.uid,
                 actor: actor,
                 reason: "hypervisor_guest_network_match"
               )
    end

    # One set containing the other is not enough: the survivor must not gain a guest it does
    # not hold, or it ends up holding two machines.
    test "a merge does not give its survivor a second guest", ctx do
      %{actor: actor} = ctx
      {:ok, two_guests} = create_device(actor, "guest-two")
      {:ok, one_guest} = create_device(actor, "guest-one")
      {:ok, _} = register_identifier(actor, two_guests.uid, :integration_id, guest_ref(ctx, 101))
      {:ok, _} = register_identifier(actor, two_guests.uid, :integration_id, guest_ref(ctx, 102))

      {:ok, _} =
        register_identifier(
          actor,
          one_guest.uid,
          :integration_id,
          guest_ref(ctx, 101),
          unique("p")
        )

      assert {:error, {:merge_blocked, :distinct_guest_identity}} =
               IdentityReconciler.merge_devices(two_guests.uid, one_guest.uid,
                 actor: actor,
                 reason: "identifier_backfill"
               )

      assert :ok =
               IdentityReconciler.merge_devices(one_guest.uid, two_guests.uid,
                 actor: actor,
                 reason: "identifier_backfill"
               )
    end

    test "a record with no guest identity merges into a guest", ctx do
      %{actor: actor} = ctx

      for {reason, type, value} <- [
            {"awx_proxmox_network_match", :integration_id, unique("awx:host:host01.example.com")},
            {"identity_resolution", :agent_id, unique("agent-guest")}
          ] do
        {:ok, guest} = create_device(actor, "guest-own")
        {:ok, other} = create_device(actor, "guest-other-source")
        {:ok, _} = register_identifier(actor, guest.uid, :integration_id, unique_guest_ref(ctx))
        {:ok, _} = register_identifier(actor, other.uid, type, value)

        assert :ok =
                 IdentityReconciler.merge_devices(other.uid, guest.uid,
                   actor: actor,
                   reason: reason
                 )
      end
    end

    # A VM re-created under a new VMID is a new guest while the old one still exists. Once the
    # old reference retires it no longer names a guest, and the records converge.
    test "a retired guest reference does not block the merge", ctx do
      %{actor: actor} = ctx
      {:ok, old} = create_device(actor, "guest-recreated-old")
      {:ok, new} = create_device(actor, "guest-recreated-new")
      {:ok, _} = register_identifier(actor, old.uid, :integration_id, guest_ref(ctx, 136))
      {:ok, _} = register_identifier(actor, new.uid, :integration_id, guest_ref(ctx, 210))

      assert {:error, {:merge_blocked, :distinct_guest_identity}} =
               IdentityReconciler.merge_devices(old.uid, new.uid,
                 actor: actor,
                 reason: "identifier_backfill"
               )

      IdentifierArchiveFixtures.archive!(:integration_id, guest_ref(ctx, 136))

      assert :ok =
               IdentityReconciler.merge_devices(old.uid, new.uid,
                 actor: actor,
                 reason: "identifier_backfill"
               )
    end
  end

  describe "agent-link anchor guard (prevent-at-source)" do
    test "a merge does not repoint an agent onto a survivor owned by a different agent",
         %{actor: actor} do
      agent_uid = unique("agent-anchor")
      other_agent_uid = unique("agent-other")

      # The agent's stable behavioral anchor: a device reciprocally owned by
      # it (ocsf_devices.agent_id == agent uid).
      {:ok, anchor_device} = create_device_owned_by(actor, "anchor-host", agent_uid)

      # The device the agent currently links to, about to be merged away. It
      # carries no agent identity, so the merge guard itself does not fire —
      # only the reassignment anchor guard is exercised.
      {:ok, from_device} = create_device(actor, "anchor-from")

      # The merge survivor, reciprocally owned by a DIFFERENT agent.
      {:ok, to_device} = create_device_owned_by(actor, "anchor-to", other_agent_uid)

      {:ok, _agent} = create_agent(actor, agent_uid, from_device.uid)

      # Manual reason bypasses the merge guard; the merge proceeds and would
      # normally drag every agent on `from` over to `to`.
      assert :ok =
               IdentityReconciler.merge_devices(from_device.uid, to_device.uid,
                 actor: actor,
                 reason: "manual_merge"
               )

      # The agent was NOT welded onto the foreign-owned survivor.
      {:ok, agent} = Agent.get_by_uid(agent_uid, actor: actor)
      refute agent.device_uid == to_device.uid

      assert_received {:telemetry_event,
                       [:serviceradar, :identity_reconciler, :agent_link, :reassign_blocked],
                       %{count: 1}, %{agent_uid: ^agent_uid, to_device_id: to_uid}}

      assert to_uid == to_device.uid

      # The anchor device remains live and reciprocally owned.
      assert {:ok, %Device{deleted_at: nil}} =
               Device.get_by_uid(anchor_device.uid, false, actor: actor)
    end

    test "a merge still repoints an agent with no conflicting anchor", %{actor: actor} do
      agent_uid = unique("agent-clean")

      {:ok, from_device} = create_device(actor, "clean-from")
      {:ok, to_device} = create_device(actor, "clean-to")

      {:ok, _agent} = create_agent(actor, agent_uid, from_device.uid)

      assert :ok =
               IdentityReconciler.merge_devices(from_device.uid, to_device.uid,
                 actor: actor,
                 reason: "manual_merge"
               )

      # No conflicting anchor -> default reassignment behavior is preserved.
      {:ok, agent} = Agent.get_by_uid(agent_uid, actor: actor)
      assert agent.device_uid == to_device.uid

      refute_received {:telemetry_event,
                       [:serviceradar, :identity_reconciler, :agent_link, :reassign_blocked], _,
                       _}
    end
  end

  describe "merge cooldown (oscillation breaker)" do
    test "blocks re-merging a pair that merged within the window, in either direction",
         %{actor: actor} do
      {:ok, device_x} = create_device(actor, "cooldown-x")
      {:ok, device_y} = create_device(actor, "cooldown-y")

      {:ok, _} =
        IdentityReconciler.record_merge(device_x.uid, device_y.uid, "ip_alias_conflict",
          actor: actor
        )

      assert {:error, {:merge_blocked, :merge_cooldown}} =
               IdentityReconciler.merge_devices(device_x.uid, device_y.uid,
                 actor: actor,
                 reason: "ip_alias_conflict"
               )

      assert {:error, {:merge_blocked, :merge_cooldown}} =
               IdentityReconciler.merge_devices(device_y.uid, device_x.uid,
                 actor: actor,
                 reason: "identifier_conflict"
               )

      assert_received {:telemetry_event,
                       [:serviceradar, :identity_reconciler, :merge, :guard_blocked], %{count: 1},
                       %{guard: :merge_cooldown}}
    end

    test "manual merges bypass the cooldown", %{actor: actor} do
      {:ok, device_x} = create_device(actor, "cooldown-manual-x")
      {:ok, device_y} = create_device(actor, "cooldown-manual-y")

      {:ok, _} =
        IdentityReconciler.record_merge(device_x.uid, device_y.uid, "ip_alias_conflict",
          actor: actor
        )

      assert :ok =
               IdentityReconciler.merge_devices(device_x.uid, device_y.uid,
                 actor: actor,
                 reason: "manual_merge"
               )
    end
  end

  describe "canonical follow (tombstone resurrection protection)" do
    test "a merged-away sr: ID resolves to the canonical survivor", %{actor: actor} do
      {:ok, device_from} = create_device(actor, "follow-from")
      {:ok, device_to} = create_device(actor, "follow-to")

      assert :ok =
               IdentityReconciler.merge_devices(device_from.uid, device_to.uid,
                 actor: actor,
                 reason: "manual_merge"
               )

      assert IdentityReconciler.follow_canonical_device_id(device_from.uid, actor) ==
               device_to.uid

      assert {:ok, canonical_uid} =
               IdentityReconciler.resolve_canonical_device_id(device_from.uid, actor)

      assert canonical_uid == device_to.uid

      # An update still carrying the merged-away ID resolves to the survivor
      # instead of resurrecting the tombstone.
      assert {:ok, resolved} =
               IdentityReconciler.resolve_device_id(
                 %{
                   device_id: device_from.uid,
                   ip: nil,
                   mac: nil,
                   partition: "default",
                   metadata: %{}
                 },
                 actor: actor
               )

      assert resolved == device_to.uid
    end

    test "bounded canonical resolution never returns an unchecked merge-chain endpoint", %{
      actor: actor
    } do
      devices =
        Enum.map(0..6, fn index ->
          {:ok, device} = create_device(actor, "bounded-follow-#{index}")
          device
        end)

      for [from, to] <- Enum.chunk_every(devices, 2, 1, :discard) do
        assert :ok =
                 IdentityReconciler.merge_devices(from.uid, to.uid,
                   actor: actor,
                   reason: "manual_merge"
                 )
      end

      [first, at_limit, within_limit, _, _, unchecked, survivor] = devices

      for device <- [first, at_limit] do
        assert {:error, :canonical_resolution_depth_exceeded} =
                 IdentityReconciler.resolve_canonical_device_id(device.uid, actor)
      end

      assert IdentityReconciler.follow_canonical_device_id(first.uid, actor) == unchecked.uid
      assert IdentityReconciler.follow_canonical_device_id(at_limit.uid, actor) == survivor.uid

      assert {:ok, canonical_uid} =
               IdentityReconciler.resolve_canonical_device_id(within_limit.uid, actor)

      assert canonical_uid == survivor.uid
    end

    test "canonical read failures remain errors for merged and purged endpoints", %{actor: actor} do
      {:ok, merged} = create_device(actor, "failed-follow-from")
      {:ok, survivor} = create_device(actor, "failed-follow-to")

      assert :ok =
               IdentityReconciler.merge_devices(merged.uid, survivor.uid,
                 actor: actor,
                 reason: "manual_merge"
               )

      missing_uid = "sr:failed-follow-missing-#{Ash.UUID.generate()}"

      for {table, device_uids} <- [
            {"merge_audit", [merged.uid, missing_uid]},
            {"ocsf_devices", [merged.uid, survivor.uid]}
          ],
          device_uid <- device_uids do
        # No Repo.transaction wrapper: inside one, Ash rolls the transaction back
        # on a read error and the throw would bypass the resolver's return value.
        Repo.query!("ALTER TABLE platform.#{table} RENAME TO _canonical_read_hidden")

        try do
          assert {:error, _reason} =
                   IdentityReconciler.resolve_canonical_device_id(device_uid, actor)
        after
          Repo.query!("ALTER TABLE platform._canonical_read_hidden RENAME TO #{table}")
        end
      end

      assert {:ok, canonical_uid} =
               IdentityReconciler.resolve_canonical_device_id(merged.uid, actor)

      assert canonical_uid == survivor.uid

      assert {:ok, ^missing_uid} =
               IdentityReconciler.resolve_canonical_device_id(missing_uid, actor)
    end

    test "a live (recreated) device is returned unchanged", %{actor: actor} do
      {:ok, device_live} = create_device(actor, "follow-live")

      assert IdentityReconciler.follow_canonical_device_id(device_live.uid, actor) ==
               device_live.uid

      assert {:ok, canonical_uid} =
               IdentityReconciler.resolve_canonical_device_id(device_live.uid, actor)

      assert canonical_uid == device_live.uid
    end

    test "an unmerge audit is cooldown evidence, not a canonical redirect", %{actor: actor} do
      {:ok, survivor} = create_device(actor, "unmerge-survivor")
      {:ok, split} = create_device(actor, "unmerge-split")

      assert {:ok, _audit} =
               MergeAudit.record(
                 %{
                   from_device_id: survivor.uid,
                   to_device_id: split.uid,
                   reason: "unmerge",
                   source: "test"
                 },
                 actor: actor
               )

      assert {:ok, _deleted} =
               survivor
               |> Ash.Changeset.for_update(:soft_delete, %{
                 deleted_reason: "test",
                 deleted_by: "test"
               })
               |> Ash.update(actor: actor)

      assert IdentityReconciler.follow_canonical_device_id(survivor.uid, actor) == survivor.uid
    end

    test "unmerge rows are not canonical lineage for survivor metric history", %{actor: actor} do
      {:ok, survivor} = create_device(actor, "lineage-survivor")
      {:ok, merged_away} = create_device(actor, "lineage-merged-away")
      {:ok, current_split} = create_device(actor, "lineage-current-split")

      assert {:ok, _audit} =
               MergeAudit.record(
                 %{
                   from_device_id: merged_away.uid,
                   to_device_id: survivor.uid,
                   reason: "manual_merge",
                   source: "test"
                 },
                 actor: actor
               )

      assert {:ok, _audit} =
               MergeAudit.record(
                 %{
                   from_device_id: current_split.uid,
                   to_device_id: survivor.uid,
                   reason: "unmerge",
                   source: "test"
                 },
                 actor: actor
               )

      assert {:ok, lineage} = MergeAudit.get_merged_from(survivor.uid, actor: actor)
      assert Enum.map(lineage, & &1.from_device_id) == [merged_away.uid]
      refute Enum.any?(lineage, &(&1.from_device_id == current_split.uid))
    end

    test "a device deleted for another reason after an unmerge resolves to itself",
         %{actor: actor} do
      {:ok, device_from} = create_device(actor, "stale-follow-from")
      {:ok, device_to} = create_device(actor, "stale-follow-to")

      assert :ok =
               IdentityReconciler.merge_devices(device_from.uid, device_to.uid,
                 actor: actor,
                 reason: "manual_merge"
               )

      assert :ok = IdentityReconciler.unmerge_device(device_from.uid, actor: actor)

      assert {:ok, restored} = Device.get_by_uid(device_from.uid, false, actor: actor)

      assert {:ok, _deleted} =
               Device.soft_delete(restored, "admin_delete", "test", actor: actor)

      # The merge row outlives the unmerge; it is not a redirect for a tombstone
      # whose deleted_reason is not "merged".
      assert IdentityReconciler.follow_canonical_device_id(device_from.uid, actor) ==
               device_from.uid
    end

    test "a merged-away id whose tombstone was purged still resolves to its survivor",
         %{actor: actor} do
      {:ok, device_from} = create_device(actor, "purged-follow-from")
      {:ok, device_to} = create_device(actor, "purged-follow-to")

      assert :ok =
               IdentityReconciler.merge_devices(device_from.uid, device_to.uid,
                 actor: actor,
                 reason: "manual_merge"
               )

      purge!(device_from.uid)

      assert IdentityReconciler.follow_canonical_device_id(device_from.uid, actor) ==
               device_to.uid

      # A source still carrying the purged id lands on the survivor instead of
      # re-creating the merged-away device.
      assert {:ok, resolved} =
               IdentityReconciler.resolve_device_id(
                 %{
                   device_id: device_from.uid,
                   ip: nil,
                   mac: nil,
                   partition: "default",
                   metadata: %{}
                 },
                 actor: actor
               )

      assert resolved == device_to.uid

      # The batch ingest path (BatchResolver) follows it too: the write lands on
      # the survivor and no row with the purged id is created.
      assert :ok =
               SyncIngestor.ingest_updates(
                 [
                   %{
                     "device_id" => device_from.uid,
                     "ip" => "198.51.100.#{rem(System.unique_integer([:positive]), 250) + 1}",
                     "hostname" => device_to.hostname,
                     "source" => "netbox",
                     "metadata" => %{}
                   }
                 ],
                 actor: actor
               )

      assert {:ok, %Device{identity_purged_at: %DateTime{}, deleted_reason: "merged"}} =
               Device.get_by_uid(device_from.uid, true, actor: actor)

      assert {:ok, %Device{deleted_at: nil}} =
               Device.get_by_uid(device_to.uid, false, actor: actor)
    end

    test "a purged id whose merge was undone resolves to itself", %{actor: actor} do
      {:ok, device_from} = create_device(actor, "purged-unmerged-from")
      {:ok, device_to} = create_device(actor, "purged-unmerged-to")

      assert :ok =
               IdentityReconciler.merge_devices(device_from.uid, device_to.uid,
                 actor: actor,
                 reason: "manual_merge"
               )

      assert :ok = IdentityReconciler.unmerge_device(device_from.uid, actor: actor)
      assert {:ok, restored} = Device.get_by_uid(device_from.uid, false, actor: actor)

      assert {:ok, _deleted} =
               Device.soft_delete(restored, "admin_delete", "test", actor: actor)

      purge!(device_from.uid)

      assert IdentityReconciler.follow_canonical_device_id(device_from.uid, actor) ==
               device_from.uid
    end

    test "legacy null-reason merge audits remain canonical redirects", %{actor: actor} do
      {:ok, merged} = create_device(actor, "legacy-null-merge")
      {:ok, survivor} = create_device(actor, "legacy-null-survivor")

      assert {:ok, _audit} =
               MergeAudit.record(
                 %{
                   from_device_id: merged.uid,
                   to_device_id: survivor.uid,
                   reason: nil,
                   source: "legacy"
                 },
                 actor: actor
               )

      assert {:ok, _deleted} =
               merged
               |> Ash.Changeset.for_update(:soft_delete, %{
                 deleted_reason: "merged",
                 deleted_by: "test"
               })
               |> Ash.update(actor: actor)

      assert IdentityReconciler.follow_canonical_device_id(merged.uid, actor) == survivor.uid
    end
  end

  describe "atomic MAC registration" do
    test "registers each atomic MAC and never the comma blob", %{actor: actor} do
      {:ok, device} = create_device(actor, "atomic-mac-host")

      mac_a = unique_mac()
      mac_b = unique_mac()

      ids =
        IdentityReconciler.extract_strong_identifiers(%{
          device_id: device.uid,
          ip: nil,
          mac: "#{mac_a},#{mac_b}",
          partition: "default",
          metadata: %{}
        })

      assert :ok = IdentityReconciler.register_identifiers(device.uid, ids, actor: actor)

      {:ok, identifiers} =
        DeviceIdentifier
        |> Ash.Query.filter(device_id == ^device.uid and identifier_type == :mac)
        |> Ash.read(actor: actor)

      values = identifiers |> Enum.map(& &1.identifier_value) |> Enum.sort()

      assert values == Enum.sort([mac_a, mac_b])
      refute Enum.any?(values, &String.contains?(&1, ","))
    end

    test "legacy blob identifier rows still resolve the device", %{actor: actor} do
      {:ok, device} = create_device(actor, "legacy-blob-host")

      mac_a = unique_mac()
      mac_b = unique_mac()
      blob = "#{mac_a},#{mac_b}"

      # Simulate a pre-validation identifier row holding the raw blob value.
      {:ok, _} = register_identifier(actor, device.uid, :mac, blob)

      ids =
        IdentityReconciler.extract_strong_identifiers(%{
          device_id: nil,
          ip: nil,
          mac: blob,
          partition: "default",
          metadata: %{}
        })

      assert {:ok, resolved} = IdentityReconciler.lookup_by_strong_identifiers(ids, actor)
      assert resolved == device.uid
    end
  end

  # Retention removes mutable inventory and identifiers; the identity tombstone
  # and merge audit remain available to reject stale events.
  defp purge!(uid) do
    assert {_stats, 1} =
             DeviceCleanupWorker.hard_delete_records(%{deleted: 0, errors: 0}, [%{uid: uid}])
  end

  defp create_device(actor, hostname) do
    attrs = %{
      uid: "sr:" <> Ecto.UUID.generate(),
      hostname: unique(hostname),
      ip: nil
    }

    Device
    |> Ash.Changeset.for_create(:create, attrs)
    |> Ash.create(actor: actor)
  end

  defp create_device_owned_by(actor, hostname, agent_uid) do
    Device
    |> Ash.Changeset.for_create(:create, %{
      uid: "sr:" <> Ecto.UUID.generate(),
      hostname: unique(hostname),
      ip: nil,
      agent_id: agent_uid
    })
    |> Ash.create(actor: actor)
  end

  defp create_agent(actor, agent_uid, device_uid) do
    Agent
    |> Ash.Changeset.for_create(
      :register_connected,
      %{
        uid: agent_uid,
        name: "Anchor Guard Test #{agent_uid}",
        host: "127.0.0.1",
        port: 50_051,
        device_uid: device_uid
      },
      actor: actor
    )
    |> Ash.create()
  end

  defp register_identifier(actor, device_id, type, value, partition \\ "default") do
    attrs = %{
      device_id: device_id,
      identifier_type: type,
      identifier_value: value,
      partition: partition,
      source: "test"
    }

    DeviceIdentifier
    |> Ash.Changeset.for_create(:register, attrs)
    |> Ash.create(actor: actor)
  end

  defp guest_ref(ctx, vmid),
    do: "proxmox:v3:#{ctx.integration}:#{ctx.controller}:cluster01:qemu:#{vmid}"

  defp unique_guest_ref(ctx), do: guest_ref(ctx, 1_000 + System.unique_integer([:positive]))

  defp guest_refs(device_uid) do
    DeviceIdentifier
    |> Ash.Query.filter(device_id == ^device_uid and identifier_type == :integration_id)
    |> Ash.read!(authorize?: false)
    |> Enum.map(& &1.identifier_value)
    |> Enum.sort()
  end

  defp guard_decision(device_uids, guard) do
    key = IdentityDecision.decision_key(:guard_block, guard, device_uids, nil)

    IdentityDecision
    |> Ash.Query.filter(decision_key == ^key)
    |> Ash.read_one!(authorize?: false)
  end

  defp create_confirmed_alias(actor, device_id, ip) do
    {:ok, alias_state} =
      DeviceAliasState
      |> Ash.Changeset.for_create(:detect, %{
        device_id: device_id,
        alias_type: :ip,
        alias_value: ip,
        partition: "default"
      })
      |> Ash.create(actor: actor)

    alias_state
    |> Ash.Changeset.for_update(:confirm, %{})
    |> Ash.update(actor: actor)
  end

  defp unique(prefix), do: "#{prefix}-#{System.unique_integer([:positive])}"

  defp unique_ip do
    a = System.unique_integer([:positive])
    "10.#{rem(div(a, 65_536), 200) + 1}.#{rem(div(a, 256), 256)}.#{rem(a, 254) + 1}"
  end

  defp unique_mac do
    suffix =
      [:positive]
      |> System.unique_integer()
      |> rem(0x1000000)
      |> Integer.to_string(16)
      |> String.pad_leading(6, "0")
      |> String.upcase()

    # 02 prefix would be locally administered; use a globally-unique OUI.
    "001A2B" <> suffix
  end

  describe "guard-block log level" do
    import ExUnit.CaptureLog

    test "a blocked merge emits no warning-level log", %{actor: actor} do
      {:ok, device_a} = create_device(actor, "log-level-host-a")
      {:ok, device_b} = create_device(actor, "log-level-host-b")
      {:ok, _} = register_identifier(actor, device_a.uid, :agent_id, unique("log-agent-a"))
      {:ok, _} = register_identifier(actor, device_b.uid, :agent_id, unique("log-agent-b"))

      log =
        capture_log([level: :warning], fn ->
          assert {:error, {:merge_blocked, :distinct_agent_identity}} =
                   IdentityReconciler.merge_devices(device_a.uid, device_b.uid,
                     actor: actor,
                     reason: "identifier_backfill"
                   )
        end)

      refute log =~ "Blocked merge", "guard block must not appear at warning level"
    end

    test "a blocked merge is still logged at info level", %{actor: actor} do
      {:ok, device_a} = create_device(actor, "log-info-host-a")
      {:ok, device_b} = create_device(actor, "log-info-host-b")
      {:ok, _} = register_identifier(actor, device_a.uid, :agent_id, unique("log-info-agent-a"))
      {:ok, _} = register_identifier(actor, device_b.uid, :agent_id, unique("log-info-agent-b"))

      log =
        capture_log([level: :info], fn ->
          assert {:error, {:merge_blocked, :distinct_agent_identity}} =
                   IdentityReconciler.merge_devices(device_a.uid, device_b.uid,
                     actor: actor,
                     reason: "identifier_backfill"
                   )
        end)

      assert log =~ "Blocked merge", "guard block must appear at info level"
    end
  end

  @ansible_source_fingerprint "sha256:" <> String.duplicate("a", 64)

  describe "Ansible automation merge guard" do
    test "blocks even manual merge while source device has an active target hold, then allows merge once cleared",
         %{actor: actor} do
      {:ok, from_device} = create_device(actor, "ansible-hold-from")
      {:ok, to_device} = create_device(actor, "ansible-hold-to")

      %{membership_id: membership_id, execution_id: execution_id, target_id: target_id} =
        insert_ansible_execution_target!(from_device.uid, actor,
          execution_state: "succeeded",
          target_status: "ok"
        )

      hold_id = insert_ansible_target_hold!(from_device.uid, membership_id, target_id)

      assert {:error, {:merge_blocked, :active_ansible_target_hold}} =
               IdentityReconciler.merge_devices(from_device.uid, to_device.uid,
                 actor: actor,
                 reason: "manual_merge"
               )

      assert_received {:telemetry_event,
                       [:serviceradar, :identity_reconciler, :merge, :guard_blocked], %{count: 1},
                       %{guard: :active_ansible_target_hold, reason: "manual_merge"}}

      assert {:ok, %Device{deleted_at: nil, identity_revision: from_rev}} =
               Device.get_by_uid(from_device.uid, false, actor: actor)

      assert {:ok, %Device{deleted_at: nil, identity_revision: to_rev}} =
               Device.get_by_uid(to_device.uid, false, actor: actor)

      assert from_rev == from_device.identity_revision
      assert to_rev == to_device.identity_revision
      assert ansible_membership_device_uid(membership_id) == from_device.uid
      assert merge_audit_count(from_device.uid) == 0

      assert %IdentityDecision{source: "manual_merge"} =
               guard_decision([from_device.uid, to_device.uid], "active_ansible_target_hold")

      clear_ansible_target_hold!(hold_id)

      assert :ok =
               IdentityReconciler.merge_devices(from_device.uid, to_device.uid,
                 actor: actor,
                 reason: "manual_merge"
               )

      assert {:ok, %Device{deleted_at: %DateTime{}}} =
               Device.get_by_uid(from_device.uid, true, actor: actor)

      assert ansible_membership_device_uid(membership_id) == to_device.uid
      assert ansible_hold_device_uid(hold_id) == from_device.uid
      assert ansible_target_device_uid(target_id) == from_device.uid
      assert ansible_execution_state(execution_id) == "succeeded"
    end

    test "blocks merge while source device has a pending/running target or non-terminal execution, then allows merge once terminal",
         %{actor: actor} do
      {:ok, from_device} = create_device(actor, "ansible-exec-from")
      {:ok, to_device} = create_device(actor, "ansible-exec-to")

      %{membership_id: membership_id, execution_id: execution_id, target_id: target_id} =
        insert_ansible_execution_target!(from_device.uid, actor,
          execution_state: "succeeded",
          target_status: "pending"
        )

      for {exec_state, target_status} <- [
            {"succeeded", "pending"},
            {"succeeded", "running"},
            {"dispatch_ambiguous", "ok"},
            {"running", "ok"}
          ] do
        set_ansible_execution_state!(execution_id, exec_state)
        set_ansible_target_status!(target_id, target_status)

        assert {:error, {:merge_blocked, :active_ansible_execution}} =
                 IdentityReconciler.merge_devices(from_device.uid, to_device.uid,
                   actor: actor,
                   reason: "manual_merge"
                 )

        assert_received {:telemetry_event,
                         [:serviceradar, :identity_reconciler, :merge, :guard_blocked],
                         %{count: 1},
                         %{guard: :active_ansible_execution, reason: "manual_merge"}}
      end

      assert {:ok, %Device{deleted_at: nil, identity_revision: from_rev}} =
               Device.get_by_uid(from_device.uid, false, actor: actor)

      assert {:ok, %Device{deleted_at: nil, identity_revision: to_rev}} =
               Device.get_by_uid(to_device.uid, false, actor: actor)

      assert from_rev == from_device.identity_revision
      assert to_rev == to_device.identity_revision
      assert ansible_membership_device_uid(membership_id) == from_device.uid
      assert merge_audit_count(from_device.uid) == 0

      assert %IdentityDecision{source: "manual_merge"} =
               guard_decision([from_device.uid, to_device.uid], "active_ansible_execution")

      set_ansible_execution_state!(execution_id, "succeeded")
      set_ansible_target_status!(target_id, "ok")

      assert :ok =
               IdentityReconciler.merge_devices(from_device.uid, to_device.uid,
                 actor: actor,
                 reason: "manual_merge"
               )

      assert {:ok, %Device{deleted_at: %DateTime{}}} =
               Device.get_by_uid(from_device.uid, true, actor: actor)

      assert ansible_membership_device_uid(membership_id) == to_device.uid
      assert ansible_target_device_uid(target_id) == from_device.uid
    end
  end

  defp insert_ansible_execution_target!(device_uid, actor, opts) do
    suffix = System.unique_integer([:positive])
    controller_id = Ash.UUID.generate()
    membership_id = Ash.UUID.generate()
    execution_state = Keyword.get(opts, :execution_state, "planned")
    target_status = Keyword.get(opts, :target_status, "pending")

    Repo.query!(
      """
      INSERT INTO platform.ansible_controllers
        (id, name, base_url, agent_id, credential_secret_id,
         sync_credential_secret_id, execution_credential_secret_id)
      VALUES (CAST(CAST($1 AS text) AS uuid), $2, 'https://awx.example.com', 'agent-merge-guard-test',
              CAST(CAST($3 AS text) AS uuid), CAST(CAST($3 AS text) AS uuid), CAST(CAST($4 AS text) AS uuid))
      """,
      [
        controller_id,
        "merge-guard-test-#{suffix}",
        CredentialIntegrationFixtures.secret_id!(),
        CredentialIntegrationFixtures.secret_id!()
      ]
    )

    Repo.query!(
      """
      INSERT INTO platform.ansible_awx_host_memberships
        (id, controller_id, inventory_id, awx_host_id, canonical_device_uid,
         source_generation, host_name, ansible_host, enabled, current,
         last_seen_at, link_disposition, source_fingerprint)
      VALUES (CAST(CAST($1 AS text) AS uuid), CAST(CAST($2 AS text) AS uuid), 34, 7, $3, 3,
              'host01.example.com', '192.0.2.10', true, true,
              (now() AT TIME ZONE 'utc'), 'approved', $4)
      """,
      [membership_id, controller_id, device_uid, @ansible_source_fingerprint]
    )

    {:ok, operation} =
      AutomationOperation.create_operation(
        %{
          tenant_id: "platform",
          action: "ansible.playbook.run",
          mutating: true,
          check_mode: false,
          initiator_principal_type: :human,
          initiator_principal_id: "merge-guard-test-#{suffix}",
          authorization_version: String.duplicate("1", 64),
          authority_ceiling: %{"target_membership_ids" => [membership_id]},
          approval_snapshot: %{},
          request_source: "db_test",
          declared_inputs: %{},
          input_classifications: %{},
          input_digest: String.duplicate("2", 64),
          target_digest: String.duplicate("3", 64),
          callback_actions: [],
          run_budget: %{},
          metadata: %{}
        },
        actor: actor
      )

    {:ok, execution} =
      AutomationExecution.create_execution(
        %{
          operation_id: operation.id,
          controller_id: controller_id,
          inventory_id: 34,
          job_template_id: 42,
          project_id: 3,
          scm_revision: String.duplicate("a", 40),
          content_sha256: String.duplicate("b", 64),
          execution_environment_id: 4,
          machine_credential_id: 5,
          credential_snapshot: %{"credential_ids" => [5]},
          check_mode: false,
          host_limit: "host01.example.com",
          dispatch_id: Ash.UUID.generate(),
          snapshot_digest: String.duplicate("c", 64),
          metadata: %{}
        },
        actor: actor
      )

    {:ok, target} =
      AutomationExecutionTarget.create_target(
        %{
          execution_id: execution.id,
          membership_id: membership_id,
          canonical_device_uid: device_uid,
          controller_id: controller_id,
          inventory_id: 34,
          awx_host_id: 7,
          membership_generation: 3,
          source_fingerprint: @ansible_source_fingerprint,
          host_name: "host01.example.com",
          ansible_host: "192.0.2.10",
          snapshot_digest: String.duplicate("d", 64)
        },
        actor: actor
      )

    set_ansible_execution_state!(execution.id, execution_state)
    set_ansible_target_status!(target.id, target_status)

    %{
      controller_id: controller_id,
      membership_id: membership_id,
      execution_id: execution.id,
      target_id: target.id
    }
  end

  defp insert_ansible_target_hold!(device_uid, membership_id, target_id) do
    hold_id = Ash.UUID.generate()

    Repo.query!(
      """
      INSERT INTO platform.ansible_automation_target_holds
        (id, canonical_device_uid, trigger_membership_id, trigger_execution_target_id,
         transaction_id, generation, trigger_phase, reason, policy_digest, evidence_digest,
         active, held_at)
      VALUES (
        CAST(CAST($1 AS text) AS uuid), $2,
        CAST(CAST($3 AS text) AS uuid), CAST(CAST($4 AS text) AS uuid),
        CAST(CAST($5 AS text) AS uuid), 1, 'critical', 'mutation_uncertain',
        $6, $7, true, (now() AT TIME ZONE 'utc')
      )
      """,
      [
        hold_id,
        device_uid,
        membership_id,
        target_id,
        Ash.UUID.generate(),
        String.duplicate("e", 64),
        String.duplicate("f", 64)
      ]
    )

    hold_id
  end

  defp clear_ansible_target_hold!(hold_id) do
    Repo.query!(
      """
      UPDATE platform.ansible_automation_target_holds
      SET active = false,
          cleared_at = (now() AT TIME ZONE 'utc'),
          cleared_by_principal_type = 'human',
          cleared_by_principal_id = 'operator-test',
          clearance_approval_id = CAST(CAST($2 AS text) AS uuid),
          clearance_policy_digest = $3,
          clearance_evidence = CAST('{"reconciled":true}' AS jsonb)
      WHERE id = CAST(CAST($1 AS text) AS uuid)
      """,
      [hold_id, Ash.UUID.generate(), String.duplicate("e", 64)]
    )
  end

  defp set_ansible_execution_state!(execution_id, state) do
    Repo.query!(
      "UPDATE platform.ansible_automation_executions SET state = $2 WHERE id = CAST(CAST($1 AS text) AS uuid)",
      [execution_id, state]
    )
  end

  defp set_ansible_target_status!(target_id, status) do
    Repo.query!(
      "UPDATE platform.ansible_automation_execution_targets SET status = $2 WHERE id = CAST(CAST($1 AS text) AS uuid)",
      [target_id, status]
    )
  end

  defp ansible_membership_device_uid(membership_id) do
    %{rows: [[uid]]} =
      Repo.query!(
        "SELECT canonical_device_uid FROM platform.ansible_awx_host_memberships WHERE id = CAST(CAST($1 AS text) AS uuid)",
        [membership_id]
      )

    uid
  end

  defp ansible_hold_device_uid(hold_id) do
    %{rows: [[uid]]} =
      Repo.query!(
        "SELECT canonical_device_uid FROM platform.ansible_automation_target_holds WHERE id = CAST(CAST($1 AS text) AS uuid)",
        [hold_id]
      )

    uid
  end

  defp ansible_target_device_uid(target_id) do
    %{rows: [[uid]]} =
      Repo.query!(
        "SELECT canonical_device_uid FROM platform.ansible_automation_execution_targets WHERE id = CAST(CAST($1 AS text) AS uuid)",
        [target_id]
      )

    uid
  end

  defp ansible_execution_state(execution_id) do
    %{rows: [[state]]} =
      Repo.query!(
        "SELECT state FROM platform.ansible_automation_executions WHERE id = CAST(CAST($1 AS text) AS uuid)",
        [execution_id]
      )

    state
  end

  defp merge_audit_count(from_device_id) do
    %{rows: [[count]]} =
      Repo.query!(
        "SELECT count(*) FROM platform.merge_audit WHERE from_device_id = $1",
        [from_device_id]
      )

    count
  end
end
