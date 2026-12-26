defmodule ServiceRadar.Inventory.IdentityStrandedRowRepairDbTest do
  use ServiceRadar.DataCase, async: true

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Inventory.Device
  alias ServiceRadar.Inventory.Identity.StrandedRowInventory
  alias ServiceRadar.Inventory.IdentityMaintenanceScheduler
  alias ServiceRadar.Inventory.IdentityStrandedRowRepair
  alias ServiceRadar.Repo
  alias ServiceRadar.SweepJobs.ObanSupport
  alias ServiceRadar.TestSupport

  @moduletag :integration

  setup_all do
    TestSupport.start_core!()
    :ok
  end

  setup do
    {:ok, actor: SystemActor.system(:identity_stranded_row_repair_test)}
  end

  test "default dry-run traverses all 24 reassignable tables without error" do
    expected_tables = MapSet.new(StrandedRowInventory.reassignable_entries(), & &1.table)

    assert MapSet.size(expected_tables) == 24

    assert {:ok, report} =
             run_until_complete(%{
               "mode" => "dry_run",
               "batch_size" => 50,
               "max_batches_per_job" => 50,
               "pause_ms" => 0
             })

    assert report.mode == :dry_run
    assert report.status == :completed
    assert report.total_repaired == 0
    assert MapSet.new(Map.keys(report.tables)) == expected_tables
  end

  test "dry-run reports multi-hop, colliding, cyclic, and non-live rows without mutating data", %{
    actor: actor
  } do
    tables = fixture_tables()

    assert {:ok, baseline} =
             run_until_complete(%{
               "mode" => "dry_run",
               "tables" => tables,
               "batch_size" => 50,
               "pause_ms" => 0
             })

    fx = seed_repair_fixture(actor)

    assert {:ok, report} =
             run_until_complete(%{
               "mode" => "dry_run",
               "tables" => fx.tables,
               "batch_size" => 2,
               "pause_ms" => 0
             })

    assert report.mode == :dry_run
    assert report.status == :completed
    assert report.total_repaired == 0

    # Both alert_move_id and superseded_alert_id sit on dev_a and resolve to dev_c.
    assert delta(report, baseline, "platform.alerts", :candidates) == 2
    assert delta(report, baseline, "platform.alerts", :cycles) == 1
    assert delta(report, baseline, "platform.alerts", :skipped_non_live_terminal) == 1
    assert report.tables["platform.alerts"].repaired == 0

    assert delta(report, baseline, "platform.anomaly_episodes", :candidates) == 2
    assert delta(report, baseline, "platform.interface_settings", :candidates) == 2
    assert delta(report, baseline, "platform.discovered_interfaces", :candidates) == 2
    assert delta(report, baseline, "platform.stateful_alert_rule_states", :candidates) == 2
    assert delta(report, baseline, "platform.device_alias_states", :candidates) == 2
    assert delta(report, baseline, "platform.device_availability_evidence", :candidates) == 1

    # Confirm zero database mutations occurred.
    assert fetch_alert_device(fx.alert_move_id) == fx.dev_a.uid
    assert fetch_alert_device(fx.superseded_alert_id) == fx.dev_a.uid
    assert fetch_episode_device(fx.ep_purged_id) == fx.purged_uid
    assert count_rows("platform.interface_settings", "device_id", fx.dev_a.uid) == 2
    assert count_rows("platform.discovered_interfaces", "device_id", fx.dev_a.uid) == 2
    assert fetch_alert_status(fx.superseded_alert_id) == "pending"
  end

  test "confirmed apply repairs chains, resolves collisions, skips unsafe merges, and is idempotent",
       %{actor: actor} do
    fx = seed_repair_fixture(actor)

    assert {:ok, report} =
             run_until_complete(%{
               "mode" => "apply",
               "confirm_apply" => true,
               "tables" => fx.tables,
               "batch_size" => 1,
               "pause_ms" => 0
             })

    assert report.mode == :apply
    assert report.status == :completed
    assert report.total_repaired == report.total_candidates

    # Multi-hop A -> B -> C alert and purged P -> B -> C episode moved to live C.
    assert fetch_alert_device(fx.alert_move_id) == fx.dev_c.uid
    assert fetch_episode_device(fx.ep_move_id) == fx.dev_c.uid
    assert fetch_episode_device(fx.ep_purged_id) == fx.dev_c.uid

    # Cyclic, non-live terminal, and reversed-merge rows were left untouched.
    assert fetch_alert_device(fx.alert_cycle_id) == fx.dev_cycle_x.uid
    assert fetch_alert_device(fx.alert_non_live_id) == fx.dev_non_live_src.uid
    assert fetch_alert_device(fx.alert_reversed_id) == fx.dev_reversed.uid

    # interface_settings: non-colliding moved, colliding survivor kept.
    assert count_rows("platform.interface_settings", "device_id", fx.dev_a.uid) == 0
    assert count_rows("platform.interface_settings", "device_id", fx.dev_c.uid) == 2

    # discovered_interfaces: non-colliding moved, colliding survivor kept.
    assert count_rows("platform.discovered_interfaces", "device_id", fx.dev_a.uid) == 0
    assert count_rows("platform.discovered_interfaces", "device_id", fx.dev_c.uid) == 2

    # stateful_alert_rule_states: colliding loser deleted and superseded alert resolved;
    # non-colliding rule state rewritten to survivor C.
    assert fetch_alert_status(fx.superseded_alert_id) == "resolved"
    assert fetch_rule_state_group_key(fx.state_move_id) =~ "device_id=#{fx.dev_c.uid}"
    assert fetch_rule_state_group_key(fx.state_collide_survivor_id) =~ "device_id=#{fx.dev_c.uid}"
    assert is_nil(fetch_rule_state_group_key(fx.state_collide_loser_id))

    # device_alias_states: colliding loser marked replaced (stays on A) and non-colliding moved.
    assert fetch_alias_state(fx.alias_collide_loser_id) == {"replaced", fx.dev_a.uid}
    assert fetch_alias_state(fx.alias_move_id) == {"confirmed", fx.dev_c.uid}

    # device_availability_evidence: newer observation from A wins on survivor C.
    assert count_rows("platform.device_availability_evidence", "device_uid", fx.dev_a.uid) == 0
    assert fetch_evidence_state(fx.dev_c.uid, fx.ev_source_kind) == "up"

    # Re-running apply is idempotent for our repaired fixture rows.
    assert {:ok, second} =
             run_until_complete(%{
               "mode" => "apply",
               "confirm_apply" => true,
               "tables" => fx.tables,
               "batch_size" => 10,
               "pause_ms" => 0
             })

    assert second.status == :completed
    assert second.total_candidates == 0
    assert second.total_repaired == 0
  end

  test "resumes cleanly from persisted keyset cursor when max_batches_per_job is hit", %{
    actor: actor
  } do
    src = create_device(actor, "resume-src")
    dst = create_device(actor, "resume-dst")
    tombstone_device(src, "merged", actor)
    insert_merge(src.uid, dst.uid)

    ids = for i <- 1..3, do: insert_alert(src.uid, "Resumable alert #{i}")

    assert {:ok, first} =
             IdentityStrandedRowRepair.run(%{
               "mode" => "apply",
               "confirm_apply" => true,
               "tables" => ["platform.alerts"],
               "batch_size" => 1,
               "max_batches_per_job" => 1,
               "pause_ms" => 0
             })

    assert first.status == :paused
    assert first.tables["platform.alerts"].batches == 1
    assert is_binary(first.cursor["platform.alerts"])

    assert {:ok, final} =
             run_until_complete(%{
               "mode" => "apply",
               "confirm_apply" => true,
               "tables" => ["platform.alerts"],
               "batch_size" => 1,
               "max_batches_per_job" => 1,
               "pause_ms" => 0,
               "cursor" => first.cursor,
               "completed_tables" => first.completed_tables
             })

    assert final.status == :completed
    assert Enum.all?(ids, &(fetch_alert_device(&1) == dst.uid))
  end

  test "table allowlist only mutates selected tables", %{actor: actor} do
    src = create_device(actor, "scope-src")
    dst = create_device(actor, "scope-dst")
    tombstone_device(src, "merged", actor)
    insert_merge(src.uid, dst.uid)

    guest_id = Ecto.UUID.generate()
    host_id = Ecto.UUID.generate()
    tag = System.unique_integer([:positive])

    Repo.query!(
      """
      INSERT INTO platform.virtualization_guests (id, provider, provider_ref, guest_type, device_uid)
      VALUES ($1::text::uuid, 'synthetic', $2, 'vm', $3)
      """,
      [guest_id, "vm-#{tag}", src.uid]
    )

    Repo.query!(
      """
      INSERT INTO platform.virtualization_hosts (id, provider, provider_ref, name, device_uid)
      VALUES ($1::text::uuid, 'synthetic', $2, $3, $4)
      """,
      [host_id, "host-#{tag}", "node-#{tag}", src.uid]
    )

    assert {:ok, report} =
             run_until_complete(%{
               "mode" => "apply",
               "confirm_apply" => true,
               "tables" => ["platform.virtualization_guests"],
               "pause_ms" => 0
             })

    assert report.total_repaired >= 1

    assert fetch_single_value(
             "SELECT device_uid FROM platform.virtualization_guests WHERE id = $1::text::uuid",
             [guest_id]
           ) == dst.uid

    assert fetch_single_value(
             "SELECT device_uid FROM platform.virtualization_hosts WHERE id = $1::text::uuid",
             [host_id]
           ) == src.uid
  end

  test "anchor-guarded device_identifiers and ocsf_agents skip conflicting moves in dry-run and apply",
       %{actor: actor} do
    tables = ["platform.device_identifiers", "platform.ocsf_agents"]

    assert {:ok, baseline} =
             run_until_complete(%{
               "mode" => "dry_run",
               "tables" => tables,
               "pause_ms" => 0
             })

    src = create_device(actor, "anchor-src")
    dst = create_device(actor, "anchor-dst")
    agent_uid = "agent-repair-#{System.unique_integer([:positive])}"
    other_agent_uid = "agent-other-#{System.unique_integer([:positive])}"
    ident_id = System.unique_integer([:positive])

    # Create live anchor for agent_uid on a third device, and own dst by other_agent_uid.
    anchor = create_device(actor, "anchor-home")

    Repo.query!("UPDATE platform.ocsf_devices SET agent_id = $2 WHERE uid = $1", [
      anchor.uid,
      agent_uid
    ])

    Repo.query!("UPDATE platform.ocsf_devices SET agent_id = $2 WHERE uid = $1", [
      dst.uid,
      other_agent_uid
    ])

    tombstone_device(src, "merged", actor)
    insert_merge(src.uid, dst.uid)

    Repo.query!(
      """
      INSERT INTO platform.device_identifiers (id, device_id, identifier_type, identifier_value)
      VALUES ($1, $2, 'agent_id', $3)
      """,
      [ident_id, src.uid, agent_uid]
    )

    Repo.query!(
      "INSERT INTO platform.ocsf_agents (uid, device_uid) VALUES ($1, $2)",
      [agent_uid, src.uid]
    )

    assert {:ok, dry_report} =
             run_until_complete(%{
               "mode" => "dry_run",
               "tables" => tables,
               "pause_ms" => 0
             })

    assert delta(dry_report, baseline, "platform.device_identifiers", :candidates) == 0

    assert delta(dry_report, baseline, "platform.device_identifiers", :skipped_anchor_blocked) ==
             1

    assert dry_report.tables["platform.device_identifiers"].repaired == 0
    assert delta(dry_report, baseline, "platform.ocsf_agents", :candidates) == 0
    assert delta(dry_report, baseline, "platform.ocsf_agents", :skipped_anchor_blocked) == 1
    assert dry_report.tables["platform.ocsf_agents"].repaired == 0

    assert {:ok, report} =
             run_until_complete(%{
               "mode" => "apply",
               "confirm_apply" => true,
               "tables" => tables,
               "pause_ms" => 0
             })

    assert delta(report, baseline, "platform.device_identifiers", :skipped_anchor_blocked) == 1
    assert delta(report, baseline, "platform.ocsf_agents", :skipped_anchor_blocked) == 1

    assert fetch_single_value(
             "SELECT device_id FROM platform.device_identifiers WHERE id = $1",
             [ident_id]
           ) == src.uid

    assert fetch_single_value(
             "SELECT device_uid FROM platform.ocsf_agents WHERE uid = $1",
             [agent_uid]
           ) == src.uid
  end

  test "IdentityMaintenanceScheduler tick schedules maintenance workers but not IdentityStrandedRowRepair" do
    assert ObanSupport.available?()
    prefix = ObanSupport.prefix()

    assert {:noreply, %{}} = IdentityMaintenanceScheduler.handle_info(:ensure_jobs, %{})

    scheduled_count =
      fetch_single_value(
        """
        SELECT count(*) FROM #{prefix}.oban_jobs
        WHERE worker = ANY($1::text[])
        """,
        [
          [
            "ServiceRadar.Infrastructure.AgentCertExpiryMonitor",
            "ServiceRadar.Inventory.AgentLinkRepairWorker",
            "ServiceRadar.Inventory.DeviceIdentifierGcWorker"
          ]
        ]
      )

    assert scheduled_count >= 1

    assert fetch_single_value(
             "SELECT count(*) FROM #{prefix}.oban_jobs WHERE worker = $1",
             ["ServiceRadar.Inventory.IdentityStrandedRowRepair"]
           ) == 0
  end

  defp fixture_tables do
    [
      "platform.stateful_alert_rule_states",
      "platform.alerts",
      "platform.anomaly_episodes",
      "platform.interface_settings",
      "platform.discovered_interfaces",
      "platform.device_alias_states",
      "platform.device_availability_evidence"
    ]
  end

  defp delta(report, baseline, table, field) do
    Map.fetch!(report.tables[table], field) - Map.fetch!(baseline.tables[table], field)
  end

  defp seed_repair_fixture(actor) do
    dev_a = create_device(actor, "chain-a")
    dev_b = create_device(actor, "chain-b")
    dev_c = create_device(actor, "chain-c")
    purged_uid = synthetic_uid("purged-p")

    dev_cycle_x = create_device(actor, "cycle-x")
    dev_cycle_y = create_device(actor, "cycle-y")
    dev_non_live_src = create_device(actor, "nonlive-src")
    dev_non_live_dst = create_device(actor, "nonlive-dst")
    dev_reversed = create_device(actor, "reversed")

    tombstone_device(dev_a, "merged", actor)
    tombstone_device(dev_b, "merged", actor)
    tombstone_device(dev_cycle_x, "merged", actor)
    tombstone_device(dev_cycle_y, "merged", actor)
    tombstone_device(dev_non_live_src, "merged", actor)
    tombstone_device(dev_non_live_dst, "manual", actor)

    insert_merge(dev_a.uid, dev_b.uid)
    insert_merge(dev_b.uid, dev_c.uid)
    insert_merge(purged_uid, dev_b.uid)
    insert_merge(dev_cycle_x.uid, dev_cycle_y.uid)
    insert_merge(dev_cycle_y.uid, dev_cycle_x.uid)
    insert_merge(dev_non_live_src.uid, dev_non_live_dst.uid)

    rev_event_id = insert_merge(dev_reversed.uid, dev_c.uid)
    insert_unmerge(dev_c.uid, dev_reversed.uid, rev_event_id)

    alert_move_id = insert_alert(dev_a.uid, "Move me")
    alert_cycle_id = insert_alert(dev_cycle_x.uid, "Cyclic")
    alert_non_live_id = insert_alert(dev_non_live_src.uid, "Non-live")
    alert_reversed_id = insert_alert(dev_reversed.uid, "Reversed")
    superseded_alert_id = insert_alert(dev_a.uid, "Superseded")

    ep_move_id = insert_episode(dev_a.uid)
    ep_purged_id = insert_episode(purged_uid)

    insert_interface_setting(dev_a.uid, "if-collide")
    insert_interface_setting(dev_a.uid, "if-unique")
    insert_interface_setting(dev_c.uid, "if-collide")

    insert_discovered_interface(dev_a.uid, "if-collide")
    insert_discovered_interface(dev_a.uid, "if-unique")
    insert_discovered_interface(dev_c.uid, "if-collide")

    rule_id = insert_stateful_rule()
    state_move_id = insert_rule_state(rule_id, "device_id=#{dev_a.uid}|kind=move", dev_a.uid, nil)

    state_collide_loser_id =
      insert_rule_state(
        rule_id,
        "device_id=#{dev_a.uid}|kind=collide",
        dev_a.uid,
        superseded_alert_id
      )

    state_collide_survivor_id =
      insert_rule_state(rule_id, "device_id=#{dev_c.uid}|kind=collide", dev_c.uid, nil)

    alias_collide_loser_id = insert_alias_state(dev_a.uid, "192.0.2.10", "confirmed")
    _alias_collide_survivor_id = insert_alias_state(dev_c.uid, "192.0.2.10", "detected")
    alias_move_id = insert_alias_state(dev_a.uid, "192.0.2.11", "confirmed")

    ev_source_kind = "synthetic_repair_#{System.unique_integer([:positive])}"
    insert_evidence(dev_c.uid, ev_source_kind, "down", ~N[2026-01-01 00:00:00])
    insert_evidence(dev_a.uid, ev_source_kind, "up", ~N[2026-01-02 00:00:00])

    %{
      tables: fixture_tables(),
      dev_a: dev_a,
      dev_b: dev_b,
      dev_c: dev_c,
      purged_uid: purged_uid,
      dev_cycle_x: dev_cycle_x,
      dev_non_live_src: dev_non_live_src,
      dev_reversed: dev_reversed,
      alert_move_id: alert_move_id,
      alert_cycle_id: alert_cycle_id,
      alert_non_live_id: alert_non_live_id,
      alert_reversed_id: alert_reversed_id,
      superseded_alert_id: superseded_alert_id,
      ep_move_id: ep_move_id,
      ep_purged_id: ep_purged_id,
      state_move_id: state_move_id,
      state_collide_loser_id: state_collide_loser_id,
      state_collide_survivor_id: state_collide_survivor_id,
      alias_collide_loser_id: alias_collide_loser_id,
      alias_move_id: alias_move_id,
      ev_source_kind: ev_source_kind
    }
  end

  defp run_until_complete(args) do
    case IdentityStrandedRowRepair.run(args) do
      {:ok, %{status: :completed} = report} ->
        {:ok, report}

      {:ok, %{status: :paused} = report} ->
        args
        |> Map.put("cursor", report.cursor)
        |> Map.put("completed_tables", report.completed_tables)
        |> run_until_complete()
        |> case do
          {:ok, next_report} -> {:ok, merge_reports(report, next_report)}
          error -> error
        end
    end
  end

  defp merge_reports(first, second) do
    merged_tables =
      Map.new(first.tables, fn {table, a} ->
        b = Map.fetch!(second.tables, table)

        {table,
         %{
           candidates: a.candidates + b.candidates,
           repaired: a.repaired + b.repaired,
           skipped_non_live_terminal: a.skipped_non_live_terminal + b.skipped_non_live_terminal,
           skipped_anchor_blocked: a.skipped_anchor_blocked + b.skipped_anchor_blocked,
           skipped_chain_changed: a.skipped_chain_changed + b.skipped_chain_changed,
           cycles: a.cycles + b.cycles,
           depth_exceeded: a.depth_exceeded + b.depth_exceeded,
           batches: a.batches + b.batches,
           complete: b.complete
         }}
      end)

    %{
      second
      | tables: merged_tables,
        total_candidates: first.total_candidates + second.total_candidates,
        total_repaired: first.total_repaired + second.total_repaired,
        totals: %{
          cycles: first.totals.cycles + second.totals.cycles,
          depth_exceeded: first.totals.depth_exceeded + second.totals.depth_exceeded,
          skipped_non_live_terminal:
            first.totals.skipped_non_live_terminal + second.totals.skipped_non_live_terminal,
          skipped_anchor_blocked:
            first.totals.skipped_anchor_blocked + second.totals.skipped_anchor_blocked,
          skipped_chain_changed:
            first.totals.skipped_chain_changed + second.totals.skipped_chain_changed
        }
    }
  end

  defp synthetic_uid(label), do: "sr:repair-#{label}-#{System.unique_integer([:positive])}"

  defp create_device(actor, label) do
    uid = synthetic_uid(label)
    ip = "192.0.2.#{rem(System.unique_integer([:positive]), 250) + 1}"

    {:ok, device} =
      Device
      |> Ash.Changeset.for_create(:create, %{
        uid: uid,
        hostname: "repair-#{label}.example.invalid",
        ip: ip,
        is_available: true
      })
      |> Ash.create(actor: actor)

    device
  end

  defp tombstone_device(device, reason, actor) do
    {:ok, _} =
      device
      |> Ash.Changeset.for_update(:soft_delete, %{deleted_reason: reason, deleted_by: "test"})
      |> Ash.update(actor: actor)
  end

  defp insert_merge(from_uid, to_uid) do
    event_id = Ecto.UUID.generate()

    Repo.query!(
      """
      INSERT INTO platform.merge_audit (event_id, from_device_id, to_device_id, reason, details, created_at)
      VALUES ($1::text::uuid, $2, $3, 'test_merge', '{}'::jsonb, (now() AT TIME ZONE 'utc'))
      """,
      [event_id, from_uid, to_uid]
    )

    event_id
  end

  defp insert_unmerge(from_uid, to_uid, original_event_id) do
    Repo.query!(
      """
      INSERT INTO platform.merge_audit (event_id, from_device_id, to_device_id, reason, details, created_at)
      VALUES ($1::text::uuid, $2, $3, 'unmerge', jsonb_build_object('original_merge_event_id', $4::text), (now() AT TIME ZONE 'utc'))
      """,
      [Ecto.UUID.generate(), from_uid, to_uid, original_event_id]
    )
  end

  defp insert_alert(device_uid, title) do
    id = Ecto.UUID.generate()

    Repo.query!(
      """
      INSERT INTO platform.alerts (id, title, severity, status, device_uid)
      VALUES ($1::text::uuid, $2, 'warning', 'pending', $3)
      """,
      [id, title, device_uid]
    )

    id
  end

  defp insert_episode(device_uid) do
    uid = "ep-repair-#{System.unique_integer([:positive])}"

    Repo.query!(
      """
      INSERT INTO platform.anomaly_episodes
        (episode_uid, finding_uid, device_uid, series_key, detector, opened_at, last_seen_at)
      VALUES ($1, $2, $3, 'cpu.util', 'zscore', (now() AT TIME ZONE 'utc'), (now() AT TIME ZONE 'utc'))
      """,
      [uid, "finding-#{uid}", device_uid]
    )

    uid
  end

  defp insert_interface_setting(device_uid, interface_uid) do
    Repo.query!(
      """
      INSERT INTO platform.interface_settings (id, device_id, interface_uid)
      VALUES ($1::text::uuid, $2, $3)
      """,
      [Ecto.UUID.generate(), device_uid, interface_uid]
    )
  end

  defp insert_discovered_interface(device_uid, interface_uid) do
    Repo.query!(
      """
      INSERT INTO platform.discovered_interfaces ("timestamp", device_id, interface_uid)
      VALUES ((now() AT TIME ZONE 'utc'), $1, $2)
      """,
      [device_uid, interface_uid]
    )
  end

  defp insert_stateful_rule do
    id = Ecto.UUID.generate()

    Repo.query!(
      """
      INSERT INTO platform.stateful_alert_rules (id, name)
      VALUES ($1::text::uuid, $2)
      """,
      [id, "repair-rule-#{System.unique_integer([:positive])}"]
    )

    id
  end

  defp insert_rule_state(rule_id, group_key, device_uid, alert_id) do
    id = Ecto.UUID.generate()

    Repo.query!(
      """
      INSERT INTO platform.stateful_alert_rule_states
        (id, rule_id, group_key, group_values, window_seconds, bucket_seconds, current_bucket_start, alert_id)
      VALUES (
        $1::text::uuid,
        $2::text::uuid,
        $3,
        jsonb_build_object('device_id', $4::text),
        60,
        10,
        (now() AT TIME ZONE 'utc'),
        $5::text::uuid
      )
      """,
      [id, rule_id, group_key, device_uid, alert_id]
    )

    id
  end

  defp insert_alias_state(device_uid, alias_value, state) do
    id = Ecto.UUID.generate()

    Repo.query!(
      """
      INSERT INTO platform.device_alias_states
        (id, device_id, alias_type, alias_value, state, first_seen_at, last_seen_at)
      VALUES (
        $1::text::uuid,
        $2,
        'ip',
        $3,
        $4,
        (now() AT TIME ZONE 'utc'),
        (now() AT TIME ZONE 'utc')
      )
      """,
      [id, device_uid, alias_value, state]
    )

    id
  end

  defp insert_evidence(device_uid, source_kind, state, observed_at) do
    expires_at = NaiveDateTime.add(observed_at, 3600, :second)

    Repo.query!(
      """
      INSERT INTO platform.device_availability_evidence
        (device_uid, source_kind, source_instance, reporter_agent_id, authority_class, state, observed_at, expires_at, state_since)
      VALUES ($1, $2, 'inst', 'agent-1', 'active_probe', $3, $4, $5, $4)
      """,
      [device_uid, source_kind, state, observed_at, expires_at]
    )
  end

  defp fetch_alert_device(id),
    do:
      fetch_single_value("SELECT device_uid FROM platform.alerts WHERE id = $1::text::uuid", [id])

  defp fetch_alert_status(id),
    do: fetch_single_value("SELECT status FROM platform.alerts WHERE id = $1::text::uuid", [id])

  defp fetch_episode_device(uid),
    do:
      fetch_single_value(
        "SELECT device_uid FROM platform.anomaly_episodes WHERE episode_uid = $1",
        [uid]
      )

  defp fetch_rule_state_group_key(id),
    do:
      fetch_single_value(
        "SELECT group_key FROM platform.stateful_alert_rule_states WHERE id = $1::text::uuid",
        [id]
      )

  defp fetch_alias_state(id) do
    case Repo.query!(
           "SELECT state, device_id FROM platform.device_alias_states WHERE id = $1::text::uuid",
           [id]
         ).rows do
      [[state, device_id]] -> {state, device_id}
      [] -> nil
    end
  end

  defp fetch_evidence_state(device_uid, source_kind) do
    fetch_single_value(
      "SELECT state FROM platform.device_availability_evidence WHERE device_uid = $1 AND source_kind = $2",
      [device_uid, source_kind]
    )
  end

  defp count_rows(table, col, val) do
    fetch_single_value("SELECT count(*) FROM #{table} WHERE #{col} = $1", [val])
  end

  defp fetch_single_value(sql, params) do
    case Repo.query!(sql, params).rows do
      [[val]] -> val
      [] -> nil
    end
  end
end
