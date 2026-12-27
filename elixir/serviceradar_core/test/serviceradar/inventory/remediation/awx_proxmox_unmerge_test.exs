defmodule ServiceRadar.Inventory.Remediation.AwxProxmoxUnmergeTest do
  @moduledoc """
  Database coverage for the `awx-proxmox-unmerge` repair and its checks, run through
  `DireRemediation` as an operator runs them: a merge of a guest of one cluster into the guest of
  another (what an AWX host bound by node name and VMID alone produced) is undone, the guest MAC
  an AWX update copied onto the merged record is archived, the rows that cannot be proved are
  kept, a replay does nothing, and `source-id-rollback` restores the joined state. Chains are
  undone in order, or reported when a merge that does not qualify blocks them.

  Every value is invented: the clusters, VMIDs, controller, hosts and MACs (IANA documentation
  OUI 00-00-5E).
  """

  use ServiceRadar.DataCase, async: false

  alias Ash.Seed
  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Automation.Ansible.Controller
  alias ServiceRadar.Inventory.Device
  alias ServiceRadar.Inventory.DeviceIdentifier
  alias ServiceRadar.Inventory.Identity.Deduplication
  alias ServiceRadar.Inventory.IntegrationIdentity
  alias ServiceRadar.Inventory.ProxmoxEnrichmentIngestor
  alias ServiceRadar.Inventory.Remediation.AwxProxmoxUnmerge
  alias ServiceRadar.Inventory.Remediation.DireRemediation
  alias ServiceRadar.Inventory.Remediation.Manifest
  alias ServiceRadar.Repo
  alias ServiceRadar.TestSupport.CredentialIntegrationFixtures

  @moduletag :integration
  @moduletag :capture_log

  @step "awx-proxmox-unmerge"
  @guest_reason "awx_proxmox_network_match"

  setup_all do
    ServiceRadar.TestSupport.start_core!()
    :ok
  end

  # The execute gate is runtime configuration of the VM, so the module runs serially and
  # restores it.
  setup do
    original = Application.get_env(:serviceradar_core, DireRemediation)
    config = original || []

    Application.put_env(
      :serviceradar_core,
      DireRemediation,
      Keyword.put(config, :enable_awx_proxmox_unmerge_execute, true)
    )

    n = System.unique_integer([:positive, :monotonic])
    dir = Path.join(System.tmp_dir!(), "awx_proxmox_unmerge_test_#{n}_#{Ecto.UUID.generate()}")
    File.mkdir_p!(dir)

    on_exit(fn ->
      File.rm_rf!(dir)

      case original do
        nil -> Application.delete_env(:serviceradar_core, DireRemediation)
        value -> Application.put_env(:serviceradar_core, DireRemediation, value)
      end
    end)

    {:ok, actor: SystemActor.system(:awx_proxmox_unmerge_test), n: n, dir: dir}
  end

  test "undoes a proved merge, gives the copied guest MACs back to the guest, and replays to nothing",
       ctx do
    w = guest_world!(ctx)
    ambiguous = ambiguous_merge!(ctx)
    scope = [awx_proxmox_unmerge_event_ids: [w.merge, ambiguous.merge]]

    assert {:ok, %{reports: %{@step => plan}}} = DireRemediation.run([steps: [@step]] ++ scope)

    assert [%{merges: [planned]}] = plan.unmerge_plan
    assert planned.event_id == w.merge
    assert planned.proofs == ["proxmox_guest_mismatch"]
    assert planned.from.uid == w.holder and planned.to.uid == w.guest_device
    assert planned.from.proxmox_guests == ["cluster-a-#{ctx.n}/#{w.vmid}"]
    assert "cluster-b-#{ctx.n}/#{w.vmid}" in planned.to.proxmox_guests

    # The AWX-written row and the row the guest's own report refreshed go to the guest's record.
    assert plan.mac_cleanup_plan
           |> Enum.map(&{&1.id, &1.device_uid, &1.decision, &1.target_uid})
           |> Enum.sort() ==
             Enum.sort([
               {w.copied_row, w.holder, "move", w.guest_device},
               {w.refreshed_row, w.holder, "move", w.guest_device}
             ])

    assert plan.mac_rows_kept == %{"locally_administered" => 1}

    assert Enum.find(plan.reported_merges, &(&1.event_id == ambiguous.merge)).disposition ==
             "no_distinguishing_evidence"

    # The dry run changed nothing.
    assert merged?(w.holder)

    manifest = Path.join(ctx.dir, "execute_1.ndjson")

    assert {:ok, %{reports: %{@step => report}}} =
             DireRemediation.run(
               [mode: :execute, steps: [@step], manifest_path: manifest, actor: ctx.actor] ++
                 scope
             )

    assert %{
             units_applied: 1,
             unmerged: 1,
             distinct_asserted: 1,
             mac_rows_moved: 2,
             mac_rows_archived: 0,
             mac_rows_not_settled: 0
           } = report

    # The pair is apart again, each with its own guest identity.
    refute merged?(w.holder)
    assert owner("integration_id", w.holder_v2) == w.holder
    assert owner("integration_id", w.guest_ref) == w.guest_device
    assert Deduplication.asserted_distinct?(w.holder, w.guest_device)

    assert [[unmerged_by]] =
             Repo.query!(
               """
               SELECT details->>'unmerged_by' FROM platform.merge_audit
               WHERE reason = 'unmerge' AND details->>'original_merge_event_id' = $1
               """,
               [w.merge]
             ).rows

    assert unmerged_by == AwxProxmoxUnmerge.unmerged_by()

    # The guest's MACs are back on the guest's record; the locally administered one stays.
    assert owner("mac", w.copied_mac) == w.guest_device
    assert owner("mac", w.refreshed_mac) == w.guest_device
    assert owner("mac", w.local_mac) == w.holder

    # The ambiguous merge stays.
    assert merged?(ambiguous.from)

    {:ok, _header, entries} = Manifest.read(manifest)
    actions = entries |> Enum.map(& &1["action"]) |> Enum.frequencies()

    assert %{
             "candidate_preflight" => 2,
             "awx_unmerge" => 1,
             "reassign_wrong_guest_mac" => 1,
             "candidate_committed" => 2
           } = actions

    # A replay finds nothing left to do.
    assert {:ok, %{reports: %{@step => replay}}} =
             DireRemediation.run(
               [
                 mode: :execute,
                 steps: [@step],
                 manifest_path: Path.join(ctx.dir, "execute_2.ndjson"),
                 actor: ctx.actor
               ] ++ scope
             )

    assert %{unmerged: 0, mac_rows_moved: 0, mac_rows_archived: 0, planned_unmerges: 0} = replay

    # The checks see the pair apart, the MAC gone and the assertion in place.
    assert {:ok, %{reports: %{"awx-proxmox-verify" => verify}}} =
             DireRemediation.run([steps: ["awx-proxmox-verify"]] ++ scope)

    for check <- verify.checks, check.check in ["A1", "A4", "A5"] do
      refute Enum.any?(check.sample, &(&1[:event_id] == w.merge or &1[:device_uid] == w.holder)),
             check.check
    end

    refute Enum.any?(
             Enum.find(verify.checks, &(&1.check == "A2")).sample,
             &(&1.event_id == w.merge)
           )
  end

  test "source-id-rollback merges the pair again and returns the moved MACs", ctx do
    w = guest_world!(ctx)
    manifest = Path.join(ctx.dir, "execute.ndjson")

    assert {:ok, _result} =
             DireRemediation.run(
               mode: :execute,
               steps: [@step],
               manifest_path: manifest,
               actor: ctx.actor,
               awx_proxmox_unmerge_event_ids: [w.merge]
             )

    refute merged?(w.holder)

    assert {:ok, %{reports: %{"source-id-rollback" => dry}}} =
             DireRemediation.run(steps: ["source-id-rollback"], rollback_manifests: [manifest])

    assert %{would_remerge: 1, would_restore_macs: 2} = dry

    assert {:ok, %{reports: %{"source-id-rollback" => rollback}}} =
             DireRemediation.run(
               mode: :execute,
               steps: ["source-id-rollback"],
               rollback_manifests: [manifest],
               manifest_path: Path.join(ctx.dir, "rollback.ndjson"),
               actor: ctx.actor
             )

    assert %{remerged: 1, macs_restored: 2, rollback_failures: 0} = rollback

    # Joined again: the MACs went back to the holder, then with it to the survivor.
    assert merged?(w.holder)
    assert owner("integration_id", w.holder_v2) == w.guest_device
    assert owner("mac", w.copied_mac) == w.guest_device
    refute Deduplication.asserted_distinct?(w.holder, w.guest_device)

    # A replayed rollback does nothing.
    assert {:ok, %{reports: %{"source-id-rollback" => replay}}} =
             DireRemediation.run(
               mode: :execute,
               steps: ["source-id-rollback"],
               rollback_manifests: [manifest],
               manifest_path: Path.join(ctx.dir, "rollback_2.ndjson"),
               actor: ctx.actor
             )

    assert %{remerged: 0, macs_restored: 0, rollback_failures: 0} = replay
  end

  test "undoes a chain survivor first, and reports a chain a non-qualifying merge blocks", ctx do
    # A merged into B, then B into C, both proved: one unit, B's merge away undone first.
    [a, b, c] = for label <- ~w(a b c), do: guest_record!(ctx, label)
    ab = historical_merge!(ctx, a, b, minutes_ago: 30)
    bc = historical_merge!(ctx, b, c, minutes_ago: 20)

    # X merged into Y (proved), then Y into Z by ordinary identity resolution, on a universal MAC
    # that Z shows as its own: that merge proves nothing wrong, so neither is undone.
    shared_mac = mac(ctx.n, 7)
    [x, y] = for label <- ~w(x y), do: guest_record!(ctx, label)
    z = guest_record!(ctx, "z", mac: shared_mac)
    identifier!(ctx.actor, y.uid, :mac, String.replace(shared_mac, ":", ""), %{})
    xy = historical_merge!(ctx, x, y, minutes_ago: 30)
    yz = historical_merge!(ctx, y, z, minutes_ago: 20, reason: "identity_resolution")

    scope = [awx_proxmox_unmerge_event_ids: [ab, bc, xy]]

    assert {:ok, %{reports: %{@step => plan}}} = DireRemediation.run([steps: [@step]] ++ scope)
    assert [%{merges: merges}] = plan.unmerge_plan
    assert Enum.map(merges, & &1.event_id) == [bc, ab]

    assert Enum.find(plan.reported_merges, &(&1.event_id == yz)).disposition ==
             "conflicting_evidence"

    blocked = Enum.find(plan.reported_merges, &(&1.event_id == xy))
    assert %{disposition: "blocked_by_later_merge", blocked_by: ^yz} = blocked

    assert {:ok, %{reports: %{@step => report}}} =
             DireRemediation.run(
               [
                 mode: :execute,
                 steps: [@step],
                 manifest_path: Path.join(ctx.dir, "chain.ndjson"),
                 actor: ctx.actor
               ] ++ scope
             )

    assert %{units_applied: 1, unmerged: 2} = report

    for record <- [a, b] do
      refute merged?(record.uid)
      assert owner("integration_id", record.v2) == record.uid
    end

    # Neither merge of the blocked chain moved.
    assert merged?(x.uid) and merged?(y.uid)
    assert owner("integration_id", x.v2) == z.uid
  end

  test "undoes a merge of another reason that rested on what a bad AWX merge brought, with it",
       ctx do
    # AWX host 2's record merged into host 1's survivor, the host bound by mistake to guest G. The
    # survivor then held G's NIC MAC, and G's own record merged into it on that MAC.
    vmid = 100 + rem(ctx.n, 800_000)
    guest_mac = mac(ctx.n, 5)

    {guest_ref, guest_device} =
      ingest_proxmox_guest!(ctx.actor, "cluster-g-#{ctx.n}", vmid, [guest_mac])

    identifier!(ctx.actor, guest_device, :integration_id, guest_ref, hypervisor(guest_ref))

    identifier!(
      ctx.actor,
      guest_device,
      :mac,
      String.replace(guest_mac, ":", ""),
      hypervisor(guest_ref)
    )

    survivor = awx_record!(ctx, 1)
    host2 = awx_record!(ctx, 2)

    poisoning =
      historical_merge!(ctx, %{uid: host2}, %{uid: survivor},
        minutes_ago: 40,
        details: %{"guest_provider_ref" => guest_ref}
      )

    chained =
      historical_merge!(ctx, %{uid: guest_device}, %{uid: survivor},
        minutes_ago: 30,
        reason: "hypervisor_guest_network_match",
        details: %{"guest_provider_ref" => guest_ref}
      )

    scope = [awx_proxmox_unmerge_event_ids: [poisoning]]

    assert {:ok, %{reports: %{@step => plan}}} = DireRemediation.run([steps: [@step]] ++ scope)
    assert [%{merges: [first, second]}] = plan.unmerge_plan
    assert {first.event_id, first.proofs} == {chained, ["tainted_evidence"]}
    assert {second.event_id, second.proofs} == {poisoning, ["different_awx_hosts"]}
    assert first.match_evidence == ["mac:" <> String.replace(guest_mac, ":", "")]

    assert {:ok, %{reports: %{@step => report}}} =
             DireRemediation.run(
               [
                 mode: :execute,
                 steps: [@step],
                 manifest_path: Path.join(ctx.dir, "poison.ndjson"),
                 actor: ctx.actor
               ] ++ scope
             )

    assert %{units_applied: 1, unmerged: 2, distinct_asserted: 2} = report

    # The guest's record and host 2's record stand apart again, each with its own identity.
    refute merged?(guest_device)
    refute merged?(host2)
    assert owner("integration_id", guest_ref) == guest_device
    assert owner("mac", guest_mac) == guest_device
    assert owner("integration_id", awx_id(2, ctx)) == host2
    assert owner("integration_id", awx_id(1, ctx)) == survivor
  end

  test "archives a copied guest MAC when no live record holds that guest", ctx do
    vmid = 100 + rem(ctx.n, 800_000)
    copied = mac(ctx.n, 6)

    {guest_ref, guest_device} =
      ingest_proxmox_guest!(ctx.actor, "cluster-c-#{ctx.n}", vmid, [copied])

    holder = guest_record!(ctx, "a2")
    survivor = guest_record!(ctx, "b2")
    copied_row = move_mac!(ctx.actor, copied, holder.uid, awx_metadata())
    soft_delete!(ctx, guest_device, "test_guest_gone")

    merge =
      historical_merge!(ctx, holder, survivor,
        minutes_ago: 20,
        details: %{"guest_provider_ref" => guest_ref}
      )

    assert {:ok, %{reports: %{@step => report}}} =
             DireRemediation.run(
               mode: :execute,
               steps: [@step],
               manifest_path: Path.join(ctx.dir, "archive.ndjson"),
               actor: ctx.actor,
               awx_proxmox_unmerge_event_ids: [merge]
             )

    assert %{unmerged: 1, mac_rows_archived: 1, mac_rows_not_settled: 0} = report
    assert owner("mac", copied) == nil
    assert archived(copied_row) == {holder.uid, AwxProxmoxUnmerge.archive_reason()}
  end

  test "accounts for a unit whose plan a write changed after an earlier unit ran", ctx do
    # Two units: C into D (newer, runs first) and B1 into B2, each two guests of different
    # clusters. B1 holds a universal MAC of its own.
    b_mac = mac(ctx.n, 9)
    [c, d, b1, b2] = for label <- ~w(c d b1 b2), do: guest_record!(ctx, label)
    identifier!(ctx.actor, b1.uid, :mac, String.replace(b_mac, ":", ""), %{})
    first = historical_merge!(ctx, c, d, minutes_ago: 10)
    second = historical_merge!(ctx, b1, b2, minutes_ago: 30)
    scope = [awx_proxmox_unmerge_event_ids: [first, second]]

    assert {:ok, %{reports: %{@step => plan}}} = DireRemediation.run([steps: [@step]] ++ scope)
    assert Enum.map(plan.unmerge_plan, &hd(&1.merges).event_id) == [first, second]

    # A sync lands between the two units and gives B2 the MAC B1 held: the pair can no longer be
    # told apart, so the second unit must not run, and must be reported.
    deadline = System.monotonic_time(:millisecond) + 60_000
    writer = Task.async(fn -> write_after_unmerge(first, b2.uid, b_mac, deadline) end)

    assert {:ok, %{reports: %{@step => report}}} =
             DireRemediation.run(
               [
                 mode: :execute,
                 steps: [@step],
                 manifest_path: Path.join(ctx.dir, "replanned.ndjson"),
                 actor: ctx.actor
               ] ++ scope
             )

    assert Task.await(writer, 65_000) == :written

    assert %{
             planned_units: 2,
             units_applied: 1,
             unit_failures: 0,
             units_not_run: 0,
             unit_accounting_failures: 0,
             units_skipped: %{"disposition_changed" => 1},
             skipped_units: [
               %{
                 event_ids: [^second],
                 reason: "disposition_changed",
                 replanned: %{^second => "conflicting_evidence"}
               }
             ]
           } = report

    refute merged?(c.uid)
    assert merged?(b1.uid)
  end

  test "verify passes after the same machine joins again, and fails on a bad merge after the repair",
       ctx do
    w = guest_world!(ctx)
    scope = [awx_proxmox_unmerge_event_ids: [w.merge]]

    assert {:error, {:step_failures, %{reports: %{"awx-proxmox-verify" => before}}}} =
             DireRemediation.run([steps: ["awx-proxmox-verify"]] ++ scope)

    assert %{status: "fail", sample: sample} = check(before, "A2")
    assert Enum.any?(sample, &(&1.event_id == w.merge))

    assert {:ok, _result} =
             DireRemediation.run(
               [
                 mode: :execute,
                 steps: [@step],
                 manifest_path: Path.join(ctx.dir, "repair.ndjson"),
                 actor: ctx.actor
               ] ++ scope
             )

    # Four minutes after the repair a backfill joins another record of guest B's machine to guest
    # B's record, on the NIC MAC the repair gave back to it.
    [[unmerged_at]] =
      Repo.query!(
        """
        SELECT created_at FROM platform.merge_audit
        WHERE reason = 'unmerge' AND details->>'original_merge_event_id' = $1
        """,
        [w.merge]
      ).rows

    repaired_at = DateTime.from_naive!(unmerged_at, "Etc/UTC")
    agent = device!(ctx.actor, "agent#{ctx.n}")
    identifier!(ctx.actor, agent, :mac, String.replace(mac(ctx.n, 8), ":", ""), %{})

    rejoin =
      historical_merge!(ctx, %{uid: agent}, %{uid: w.guest_device},
        at: DateTime.shift(repaired_at, minute: 4),
        reason: "identifier_backfill",
        details: %{"evidence" => [%{"type" => "mac", "value" => w.copied_mac}]}
      )

    assert {:ok, %{reports: %{"awx-proxmox-verify" => after_rejoin}}} =
             DireRemediation.run([steps: ["awx-proxmox-verify"]] ++ scope)

    for name <- ["A2", "A3"] do
      assert %{status: "pass"} = check(after_rejoin, name), name
    end

    # The step does not judge the rejoin at all: the poison of the undone merge has ended.
    assert {:ok, %{reports: %{@step => replan}}} = DireRemediation.run(steps: [@step])

    judged =
      Enum.map(replan.reported_merges, & &1.event_id) ++
        Enum.flat_map(replan.unmerge_plan, fn unit -> Enum.map(unit.merges, & &1.event_id) end)

    refute rejoin in judged

    # A holder of another cluster merged into guest B's record after the repair is still caught.
    late = guest_record!(ctx, "late")

    bad =
      historical_merge!(ctx, late, %{uid: w.guest_device},
        at: DateTime.shift(repaired_at, minute: 6),
        details: %{"guest_provider_ref" => w.guest_ref}
      )

    assert {:error, {:step_failures, %{reports: %{"awx-proxmox-verify" => after_bad}}}} =
             DireRemediation.run([steps: ["awx-proxmox-verify"]] ++ scope)

    for name <- ["A2", "A3"] do
      assert %{status: "fail", sample: sample} = check(after_bad, name)
      assert Enum.map(sample, & &1.event_id) == [bad], name
    end
  end

  test "an undone merge leaves the survivor nothing of the merged guest, so enrichment does not merge it back",
       ctx do
    w = restored_survivor_world!(ctx)

    # Under the repair, the survivor gave back what was projected onto it with guest G's rows,
    # and kept its own AWX host; the unmerge audit row says what it removed.
    assert survivor_projections(w.awx_record) == {nil, nil, nil, nil, w.awx_record_host}

    assert %{"mac" => _mac, "metadata" => %{"integration_id" => guest_ref}} =
             dropped_projections(w.merge)["survivor"]

    assert guest_ref == w.guest_ref

    # The next Proxmox report of guest G: its device is the record that holds its identity now.
    # Neither the AWX record whose own claim is another VMID nor guest G's restored AWX record
    # (which holds no universally administered MAC identifier row after the repair) is merged
    # back into it on VMID, node, or address hints alone.
    ingest_proxmox_guest!(ctx.actor, w.cluster, w.vmid, [w.guest_mac], w.scope)

    refute merged?(w.awx_record)
    assert merged_into(w.awx_record) == nil
    assert merged_into(w.guest_awx) == nil

    assert {:ok, %{reports: %{"awx-proxmox-verify" => verify}}} =
             DireRemediation.run(
               steps: ["awx-proxmox-verify"],
               awx_proxmox_unmerge_event_ids: [w.merge]
             )

    for name <- ["A1", "A2", "A3"], do: assert(%{status: "pass"} = check(verify, name), name)
  end

  test "a merge after the repair that joins a restored record to another AWX host's record is planned and fails verify",
       ctx do
    w = restored_survivor_world!(ctx)
    ingest_proxmox_guest!(ctx.actor, w.cluster, w.vmid, [w.guest_mac], w.scope)
    assert merged_into(w.guest_awx) == nil

    # Place guest G's restored AWX host identifier on guest G's record so that the
    # late merge joins w.awx_record to another AWX host's record without relying on
    # the removed VMID/node/address enrichment heuristic.
    Repo.query!(
      "UPDATE platform.device_identifiers SET device_id = $2 WHERE device_id = $1",
      [w.guest_awx, w.guest_record]
    )

    # As an older core did after the repair: the AWX record's own row had gone to its machine's
    # record, and enrichment merged it into guest G's record on what was still projected onto it.
    elsewhere = device!(ctx.actor, "own#{ctx.n}")

    Repo.query!(
      "UPDATE platform.device_identifiers SET device_id = $2 WHERE device_id = $1",
      [w.awx_record, elsewhere]
    )

    late =
      historical_merge!(ctx, %{uid: w.awx_record}, %{uid: w.guest_record},
        at: DateTime.shift(w.repaired_at, minute: 5),
        reason: "hypervisor_guest_network_match",
        details: %{
          "guest_provider_ref" => w.guest_ref,
          "dropped_source_metadata" => %{"awx" => w.awx_record_awx}
        }
      )

    assert {:ok, %{reports: %{@step => plan}}} = DireRemediation.run(steps: [@step])
    planned = Enum.flat_map(plan.unmerge_plan, & &1.merges)
    assert %{proofs: ["different_awx_hosts"]} = Enum.find(planned, &(&1.event_id == late))

    assert {:error, {:step_failures, %{reports: %{"awx-proxmox-verify" => verify}}}} =
             DireRemediation.run(
               steps: ["awx-proxmox-verify"],
               awx_proxmox_unmerge_event_ids: [w.merge]
             )

    for name <- ["A2", "A3"] do
      assert %{status: "fail", sample: sample} = check(verify, name)
      assert Enum.map(sample, & &1.event_id) == [late], name
    end
  end

  # A merge proved only by AWX host ids where the from-side id names a superseded
  # membership row (expired, not current, quarantined) and the survivor-side id names
  # its current replacement in the same inventory is not a different machine: no unit
  # is planned for it.
  test "a merge on a re-created AWX host is not proved different", ctx do
    w = recreated_host_world!(ctx, :superseded)

    assert {:ok, %{reports: %{@step => plan}}} =
             DireRemediation.run(
               steps: [@step],
               awx_proxmox_unmerge_event_ids: [w.merge]
             )

    entry = Enum.find(plan.reported_merges, &(&1.event_id == w.merge))
    assert entry.disposition == "no_distinguishing_evidence"
    assert Enum.flat_map(plan.unmerge_plan, & &1.merges) == []
  end

  # The guard must not clear real distinct-host merges: two current rows still prove
  # different, as do rows of different inventories.
  test "two current AWX hosts still prove different", ctx do
    w = recreated_host_world!(ctx, :both_current)

    assert {:ok, %{reports: %{@step => plan}}} =
             DireRemediation.run(
               steps: [@step],
               awx_proxmox_unmerge_event_ids: [w.merge]
             )

    planned = Enum.flat_map(plan.unmerge_plan, & &1.merges)

    assert %{proofs: ["different_awx_hosts"], disposition: "unmerge"} =
             Enum.find(planned, &(&1.event_id == w.merge))
  end

  test "AWX hosts of different inventories still prove different", ctx do
    w = recreated_host_world!(ctx, :different_inventory)

    assert {:ok, %{reports: %{@step => plan}}} =
             DireRemediation.run(
               steps: [@step],
               awx_proxmox_unmerge_event_ids: [w.merge]
             )

    planned = Enum.flat_map(plan.unmerge_plan, & &1.merges)

    assert %{proofs: ["different_awx_hosts"], disposition: "unmerge"} =
             Enum.find(planned, &(&1.event_id == w.merge))
  end

  # A VM record merged into another record on AWX host ids, with membership rows for
  # the re-created host: the old row expired, quarantined and not current, the new row
  # current at the same controller, inventory and ansible_host. Variants keep both rows
  # current, or put the replacement in another inventory, and must still prove different.
  defp recreated_host_world!(ctx, variant) do
    controller = seed_controller!(ctx)
    controller_id = controller.id
    old_host = 100 + rem(ctx.n, 89_999)
    new_host = old_host + 1
    inventory = 10 + rem(ctx.n, 89)
    ansible_host = "qemu136-#{ctx.n}.example.com"

    from = device!(ctx.actor, "vm136-#{ctx.n}")

    identifier!(
      ctx.actor,
      from,
      :integration_id,
      "awx:v2:#{controller_id}:host:#{old_host}",
      awx_metadata()
    )

    survivor = device!(ctx.actor, "survivor#{ctx.n}")

    identifier!(
      ctx.actor,
      survivor,
      :integration_id,
      "awx:v2:#{controller_id}:host:#{new_host}",
      awx_metadata()
    )

    {old_inventory, old_current, old_expired, old_disposition, new_inventory} =
      case variant do
        :superseded -> {inventory, false, true, "quarantined", inventory}
        :both_current -> {inventory, true, false, "approved", inventory}
        :different_inventory -> {inventory, false, true, "quarantined", inventory + 1}
      end

    quarantined_at = DateTime.truncate(DateTime.utc_now(), :second)

    old_extra =
      if old_disposition == "quarantined",
        do: [quarantine_reason: "approved_device_changed", quarantined_at: quarantined_at],
        else: [canonical_device_uid: from]

    membership!(
      controller_id,
      old_inventory,
      old_host,
      ansible_host,
      [current: old_current, expired?: old_expired, link_disposition: old_disposition] ++
        old_extra
    )

    membership!(controller_id, new_inventory, new_host, ansible_host,
      current: true,
      expired?: false,
      link_disposition: "approved",
      canonical_device_uid: survivor
    )

    merge =
      historical_merge!(ctx, %{uid: from}, %{uid: survivor},
        minutes_ago: 60,
        reason: "awx_host_network_match",
        details: %{"corroboration" => "ip_host_name"}
      )

    if old_disposition == "quarantined" do
      # Source retirement archives the superseded row once the replacement is
      # current, so only the merge audit still names the old id: the planner
      # must find it there, not in the live identifier rows.
      %{num_rows: 1} =
        Repo.query!(
          "DELETE FROM platform.device_identifiers WHERE identifier_type = 'integration_id' AND identifier_value = $1",
          ["awx:v2:#{controller_id}:host:#{old_host}"]
        )
    end

    %{merge: merge}
  end

  defp seed_controller!(ctx) do
    Seed.seed!(Controller, %{
      name: "recreated-host-#{ctx.n}",
      base_url: "https://awx.example.com",
      agent_id: "recreated-host-agent-#{ctx.n}",
      credential_secret_id: CredentialIntegrationFixtures.secret_id!()
    })
  end

  defp membership!(controller_id, inventory, host, ansible_host, opts) do
    now = DateTime.truncate(DateTime.utc_now(), :second)

    expired_at =
      if Keyword.fetch!(opts, :expired?),
        do: DateTime.shift(now, hour: -1)

    %{rows: [[_id]]} =
      Repo.query!(
        """
        INSERT INTO platform.ansible_awx_host_memberships
          (controller_id, inventory_id, awx_host_id, host_name, ansible_host, current,
           last_seen_at, expired_at, link_disposition, canonical_device_uid,
           quarantine_reason, quarantined_at, source_generation, source_fingerprint)
        VALUES (($1::text)::uuid, $2, $3, $4, $5, $6, $7, $8, $9, $10, $11, $12, 1, $13)
        RETURNING id
        """,
        [
          controller_id,
          inventory,
          host,
          "qemu136-#{host}.example.com",
          ansible_host,
          Keyword.fetch!(opts, :current),
          now,
          expired_at,
          Keyword.fetch!(opts, :link_disposition),
          Keyword.get(opts, :canonical_device_uid),
          Keyword.get(opts, :quarantine_reason),
          Keyword.get(opts, :quarantined_at),
          "recreated-host-fixture"
        ]
      )

    :ok
  end

  # -- worlds -------------------------------------------------------------------------------

  # The shape the repair met: guest G's record, carrying the AWX row of G's own AWX host, was
  # merged into the record of AWX host 1 (whose own claim is another VMID). While that record held
  # G's rows, enrichment and sync wrote G's binding, VMID and NIC MAC onto it. A later sync gave
  # G's identity to a record of its own. Then the repair undid the merge.
  defp restored_survivor_world!(ctx) do
    vmid = 100 + rem(ctx.n, 800_000)
    cluster = "cluster-g-#{ctx.n}"
    scope = proxmox_scope()
    guest_mac = mac(ctx.n, 21)
    normalized_guest_mac = String.replace(guest_mac, ":", "")

    {guest_ref, guest_awx} = ingest_proxmox_guest!(ctx.actor, cluster, vmid, [guest_mac], scope)
    identifier!(ctx.actor, guest_awx, :integration_id, guest_ref, hypervisor(guest_ref))
    identifier!(ctx.actor, guest_awx, :mac, normalized_guest_mac, hypervisor(guest_ref))
    identifier!(ctx.actor, guest_awx, :integration_id, awx_id(2, ctx), awx_metadata())

    merge_metadata!(guest_awx, %{
      "awx" =>
        awx_claim(ctx, 2, %{
          "proxmox_vmid" => vmid,
          "proxmox_node" => "pve01",
          "ansible_host" => guest_ip(vmid, 0)
        })
    })

    awx_record_awx =
      awx_claim(ctx, 1, %{
        "proxmox_vmid" => vmid + 1,
        "proxmox_node" => "node-b",
        "ansible_host" => "198.51.100.#{rem(ctx.n, 200) + 20}"
      })

    awx_record = awx_record!(ctx, 1)
    merge_metadata!(awx_record, %{"awx" => awx_record_awx})

    merge =
      historical_merge!(ctx, %{uid: guest_awx}, %{uid: awx_record},
        minutes_ago: 30,
        details: %{"guest_provider_ref" => guest_ref}
      )

    Repo.query!("UPDATE platform.ocsf_devices SET mac = $2 WHERE uid = $1", [
      awx_record,
      guest_mac
    ])

    merge_metadata!(awx_record, %{
      "integration_id" => guest_ref,
      "integration_type" => "hypervisor",
      "hypervisor_provider" => "proxmox",
      "hypervisor_provider_ref" => guest_ref,
      "hypervisor_vmid" => vmid,
      "mac_addresses" => [normalized_guest_mac]
    })

    guest_record = device!(ctx.actor, "guest#{ctx.n}")

    Repo.query!(
      """
      UPDATE platform.device_identifiers SET device_id = $2
      WHERE device_id = $1 AND identifier_value = ANY($3::text[])
      """,
      [awx_record, guest_record, [guest_ref, normalized_guest_mac]]
    )

    assert {:ok, %{reports: %{@step => %{unmerged: 1}}}} =
             DireRemediation.run(
               mode: :execute,
               steps: [@step],
               manifest_path: Path.join(ctx.dir, "restored.ndjson"),
               actor: ctx.actor,
               awx_proxmox_unmerge_event_ids: [merge]
             )

    [[unmerged_at]] =
      Repo.query!(
        """
        SELECT created_at FROM platform.merge_audit
        WHERE reason = 'unmerge' AND details->>'original_merge_event_id' = $1
        """,
        [merge]
      ).rows

    %{
      vmid: vmid,
      cluster: cluster,
      scope: scope,
      guest_ref: guest_ref,
      guest_mac: guest_mac,
      guest_awx: guest_awx,
      guest_record: guest_record,
      awx_record: awx_record,
      awx_record_awx: awx_record_awx,
      awx_record_host: "#{ctx.n}1",
      merge: merge,
      repaired_at: DateTime.from_naive!(unmerged_at, "Etc/UTC")
    }
  end

  # A guest of cluster B, reported by its own Proxmox integration, and a guest of cluster A with the
  # same VMID (the holder) that the AWX reconciliation merged into it. Before the merge the holder
  # held three of the cluster B guest's NIC MACs: one an AWX update wrote, one the guest's own
  # Proxmox report refreshed since, and a locally administered one.
  defp guest_world!(ctx) do
    vmid = 100 + rem(ctx.n, 800_000)
    [copied, refreshed, own] = for nic <- 1..3, do: mac(ctx.n, nic)
    local = local_mac(ctx.n, 4)

    {guest_ref, guest_device} =
      ingest_proxmox_guest!(ctx.actor, "cluster-b-#{ctx.n}", vmid, [copied, refreshed, local])

    identifier!(ctx.actor, guest_device, :integration_id, guest_ref, hypervisor(guest_ref))

    holder = device!(ctx.actor, "holder#{ctx.n}")
    holder_v2 = "proxmox:v2:cluster-a-#{ctx.n}:vm:#{vmid}"
    identifier!(ctx.actor, holder, :integration_id, holder_v2, hypervisor(holder_v2))
    identifier!(ctx.actor, holder, :mac, own, %{"integration_type" => "sweep"})

    copied_row = move_mac!(ctx.actor, copied, holder, awx_metadata())
    refreshed_row = move_mac!(ctx.actor, refreshed, holder, hypervisor(guest_ref))
    move_mac!(ctx.actor, local, holder, awx_metadata())

    merge =
      historical_merge!(ctx, %{uid: holder}, %{uid: guest_device},
        minutes_ago: 60,
        details: %{"guest_provider_ref" => guest_ref, "corroboration" => "mac"}
      )

    %{
      vmid: vmid,
      guest_ref: guest_ref,
      guest_device: guest_device,
      holder: holder,
      holder_v2: holder_v2,
      merge: merge,
      copied_mac: copied,
      copied_row: copied_row,
      refreshed_mac: refreshed,
      refreshed_row: refreshed_row,
      local_mac: local
    }
  end

  # An AWX record merged into a device that holds nothing to tell them apart.
  defp ambiguous_merge!(ctx) do
    awx = device!(ctx.actor, "awx#{ctx.n}")

    identifier!(
      ctx.actor,
      awx,
      :integration_id,
      "awx:v2:00000000-0000-4000-8000-0000000000c1:host:#{ctx.n}",
      awx_metadata()
    )

    survivor = device!(ctx.actor, "sweep#{ctx.n}")

    merge =
      historical_merge!(ctx, %{uid: awx}, %{uid: survivor},
        minutes_ago: 50,
        reason: "awx_host_network_match",
        details: %{"corroboration" => "ip_host_name"}
      )

    %{from: awx, merge: merge}
  end

  # A record holding its own cluster's guest identity: every one of them has the same VMID in a
  # cluster of its own, so any two are different machines.
  defp guest_record!(ctx, label, attrs \\ []) do
    uid = device!(ctx.actor, "#{label}#{ctx.n}", Map.new(attrs))
    v2 = "proxmox:v2:cluster-#{label}-#{ctx.n}:vm:101"
    identifier!(ctx.actor, uid, :integration_id, v2, hypervisor(v2))
    %{uid: uid, v2: v2}
  end

  # -- fixtures -----------------------------------------------------------------------------

  defp proxmox_scope do
    %{
      integration_id: Ecto.UUID.generate(),
      controller_id: Ecto.UUID.generate(),
      partition_id: "default"
    }
  end

  # The ingestor skips a guest with no address, so each NIC gets an invented one, distinct per
  # test (the VMID follows the test's number) and per NIC. Never `.1`: the first host of its own
  # prefix counts as a gateway, not as the guest's address.
  defp guest_ip(vmid, nic), do: "192.0.2.#{rem(vmid, 84) * 3 + 2 + nic}"

  defp ingest_proxmox_guest!(actor, cluster, vmid, macs, scope \\ proxmox_scope()) do
    interfaces =
      macs
      |> Enum.with_index()
      |> Enum.map(fn {mac, i} ->
        %{
          "name" => "eth#{i}",
          "mac_address" => mac,
          "ip_addresses" => [guest_ip(vmid, i) <> "/24"],
          "source" => "config+agent"
        }
      end)

    payload = %{
      "observed_at" => DateTime.to_iso8601(DateTime.utc_now()),
      "details" => %{
        "schema" => "serviceradar.proxmox_enrichment.v1",
        "targets" => [
          %{
            "cluster" => [%{"type" => "cluster", "name" => cluster}],
            "nodes" => [%{"node" => "pve01", "status" => "online"}],
            "guests" => [
              %{
                "node" => "pve01",
                "type" => "qemu",
                "vmid" => vmid,
                "name" => "vm#{vmid}",
                "status" => "running",
                "interfaces" => interfaces
              }
            ]
          }
        ]
      }
    }

    assert :ok = ProxmoxEnrichmentIngestor.ingest(payload, %{}, actor: actor, source_scope: scope)

    {:ok, identity} =
      IntegrationIdentity.proxmox_v3_fields(
        scope.integration_id,
        scope.controller_id,
        cluster,
        "qemu",
        vmid
      )

    [[uid]] =
      Repo.query!(
        "SELECT device_uid FROM platform.virtualization_guests WHERE provider_ref = $1",
        [identity.provider_ref]
      ).rows

    {identity.provider_ref, uid}
  end

  defp device!(actor, label, attrs \\ %{}) do
    uid = "sr:" <> Ecto.UUID.generate()

    {:ok, _device} =
      Device
      |> Ash.Changeset.for_create(
        :create,
        Map.merge(
          %{uid: uid, hostname: "#{label}.example.com", name: label, type: "Server", type_id: 1},
          attrs
        ),
        actor: actor
      )
      |> Ash.create()

    uid
  end

  # An AWX host's record, holding its v2 id of one invented controller.
  defp awx_record!(ctx, host) do
    uid = device!(ctx.actor, "awxhost#{host}-#{ctx.n}")
    identifier!(ctx.actor, uid, :integration_id, awx_id(host, ctx), awx_metadata())
    uid
  end

  defp awx_id(host, ctx), do: "awx:v2:00000000-0000-4000-8000-0000000000c1:host:#{ctx.n}#{host}"

  # The `awx` metadata an AWX update writes for host `host` of `awx_id/2`'s controller.
  defp awx_claim(ctx, host, declared) do
    Map.merge(
      %{
        "controller_id" => "00000000-0000-4000-8000-0000000000c1",
        "host_id" => "#{ctx.n}#{host}"
      },
      declared
    )
  end

  defp merge_metadata!(uid, metadata) do
    Repo.query!(
      "UPDATE platform.ocsf_devices SET metadata = COALESCE(metadata, '{}'::jsonb) || $2::jsonb WHERE uid = $1",
      [uid, metadata]
    )
  end

  defp soft_delete!(ctx, uid, reason) do
    {:ok, device} = Device.get_by_uid(uid, false, actor: ctx.actor)

    {:ok, _tombstone} =
      device
      |> Ash.Changeset.for_update(:soft_delete, %{deleted_reason: reason, deleted_by: "test"})
      |> Ash.update(actor: ctx.actor)
  end

  defp identifier!(actor, uid, type, value, metadata) do
    {:ok, _identifier} =
      DeviceIdentifier
      |> Ash.Changeset.for_create(:upsert, %{
        device_id: uid,
        identifier_type: type,
        identifier_value: value,
        partition: "default",
        confidence: :strong,
        source: "sync_ingestor",
        metadata: metadata
      })
      |> Ash.create(actor: actor)
  end

  # Before the fix, the row of each of these guest MACs sat on the holder instead of the guest's
  # device, last written as `metadata` says.
  defp move_mac!(actor, mac, uid, metadata) do
    value = String.replace(mac, ":", "")
    identifier!(actor, uid, :mac, value, metadata)

    [[id]] =
      Repo.query!(
        """
        UPDATE platform.device_identifiers SET device_id = $2, metadata = $3
        WHERE identifier_type = 'mac' AND identifier_value = $1 AND partition = 'default'
        RETURNING id
        """,
        [value, uid, metadata]
      ).rows

    id
  end

  defp hypervisor(ref),
    do: %{"integration_type" => "hypervisor", "hypervisor_provider_ref" => ref}

  defp awx_metadata,
    do: %{
      "integration_type" => "awx",
      "sync_service_id" => "00000000-0000-4000-8000-00000000a1a1"
    }

  # A merge as the AWX reconciliation recorded it before the fix: the merged record's identifiers
  # move to the survivor and are listed in `source_identifiers`, and the merged record becomes a
  # `merged` tombstone. The audit time is set (`minutes_ago`, or `at`), so a test can order merges.
  defp historical_merge!(ctx, from, to, opts) do
    reason = Keyword.get(opts, :reason, @guest_reason)

    created_at =
      Keyword.get_lazy(opts, :at, fn ->
        DateTime.shift(DateTime.utc_now(), minute: -Keyword.fetch!(opts, :minutes_ago))
      end)

    source_identifiers =
      Enum.map(
        Repo.query!(
          """
          SELECT identifier_type::text, identifier_value, partition
          FROM platform.device_identifiers WHERE device_id = $1
          ORDER BY identifier_type, identifier_value
          """,
          [from.uid]
        ).rows,
        fn [type, value, partition] ->
          %{"type" => type, "value" => value, "partition" => partition}
        end
      )

    Repo.query!(
      "UPDATE platform.device_identifiers SET device_id = $2 WHERE device_id = $1",
      [from.uid, to.uid]
    )

    {:ok, device} = Device.get_by_uid(from.uid, false, actor: ctx.actor)
    soft_delete!(ctx, from.uid, "merged")

    details =
      Map.merge(
        %{
          "awx_integration_id" => nil,
          "guest_provider_ref" => nil,
          "corroboration" => "ip_proxmox",
          "source_identifiers" => source_identifiers,
          "source_archived_identifiers" => [],
          "from_device_hostname" => device.hostname,
          "from_device_ip" => nil,
          "to_device_ip_before" => nil
        },
        Keyword.get(opts, :details, %{})
      )

    [[event_id]] =
      Repo.query!(
        """
        INSERT INTO platform.merge_audit
          (event_id, from_device_id, to_device_id, reason, source, details, created_at)
        VALUES (gen_random_uuid(), $1, $2, $3, 'identity_reconciler', $4, $5)
        RETURNING event_id::text
        """,
        [
          from.uid,
          to.uid,
          reason,
          details,
          DateTime.to_naive(DateTime.truncate(created_at, :second))
        ]
      ).rows

    event_id
  end

  # A sync that lands while the step runs: once `event_id` has been undone, `uid` shows `mac` as
  # its display MAC. Each try is one statement, and a unit's transaction holds the module's shared
  # sandbox connection while it runs, so the write lands after the unit that undid `event_id`
  # commits and before the next unit's transaction begins.
  defp write_after_unmerge(event_id, uid, mac, deadline) do
    %{num_rows: written} =
      Repo.query!(
        """
        UPDATE platform.ocsf_devices SET mac = $2
        WHERE uid = $1
          AND EXISTS (
            SELECT 1 FROM platform.merge_audit
            WHERE reason = 'unmerge' AND details->>'original_merge_event_id' = $3
          )
        """,
        [uid, mac, event_id]
      )

    cond do
      written == 1 -> :written
      System.monotonic_time(:millisecond) > deadline -> :timed_out
      true -> write_after_unmerge(event_id, uid, mac, deadline)
    end
  end

  # -- reads --------------------------------------------------------------------------------

  defp check(report, name), do: Enum.find(report.checks, &(&1.check == name))

  # The record's display MAC, its `mac_addresses`, the guest binding it names and its AWX host.
  defp survivor_projections(uid) do
    [[mac, macs, integration_id, provider_ref, awx_host]] =
      Repo.query!(
        """
        SELECT mac, metadata->'mac_addresses', metadata->>'integration_id',
               metadata->>'hypervisor_provider_ref', metadata->'awx'->>'host_id'
        FROM platform.ocsf_devices WHERE uid = $1
        """,
        [uid]
      ).rows

    {mac, macs, integration_id, provider_ref, awx_host}
  end

  defp dropped_projections(event_id) do
    [[dropped]] =
      Repo.query!(
        """
        SELECT details->'dropped_projections' FROM platform.merge_audit
        WHERE reason = 'unmerge' AND details->>'original_merge_event_id' = $1
        """,
        [event_id]
      ).rows

    dropped
  end

  # The record the newest merge of `uid` took it into, or nil.
  defp merged_into(uid) do
    case Repo.query!(
           """
           SELECT to_device_id FROM platform.merge_audit
           WHERE from_device_id = $1 AND reason <> 'unmerge'
             AND NOT EXISTS (
               SELECT 1 FROM platform.merge_audit u
               WHERE u.reason = 'unmerge'
                 AND u.details->>'original_merge_event_id' = merge_audit.event_id::text
             )
           ORDER BY created_at DESC LIMIT 1
           """,
           [uid]
         ).rows do
      [[to]] -> to
      [] -> nil
    end
  end

  defp merged?(uid) do
    [[deleted_reason]] =
      Repo.query!("SELECT deleted_reason FROM platform.ocsf_devices WHERE uid = $1", [uid]).rows

    deleted_reason == "merged"
  end

  defp owner(type, value) do
    case Repo.query!(
           """
           SELECT device_id FROM platform.device_identifiers
           WHERE identifier_type = $1 AND identifier_value = $2
           """,
           [type, identifier_value(type, value)]
         ).rows do
      [[uid]] -> uid
      [] -> nil
    end
  end

  defp identifier_value("mac", value), do: String.replace(value, ":", "")
  defp identifier_value(_type, value), do: value

  defp archived(id) do
    case Repo.query!(
           "SELECT device_id, archive_reason FROM platform.device_identifier_archive WHERE id = $1",
           [id]
         ).rows do
      [[uid, reason]] -> {uid, reason}
      [] -> nil
    end
  end

  # A universally administered MAC: bit 1 of the first octet is clear.
  defp mac(n, nic), do: format_mac([0x00, 0x00, 0x5E, rem(div(n, 256), 256), rem(n, 256), nic])

  # A locally administered MAC: bit 1 of the first octet is set.
  defp local_mac(n, nic),
    do: format_mac([0x02, 0x00, 0x5E, rem(div(n, 256), 256), rem(n, 256), nic])

  defp format_mac(octets) do
    Enum.map_join(octets, ":", &(&1 |> Integer.to_string(16) |> String.pad_leading(2, "0")))
  end
end
