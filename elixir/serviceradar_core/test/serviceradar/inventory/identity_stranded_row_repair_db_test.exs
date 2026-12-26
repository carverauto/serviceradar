defmodule ServiceRadar.Inventory.IdentityStrandedRowRepairDbTest do
  use ServiceRadar.DataCase, async: true

  alias Ash.Error.Forbidden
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

  test "dry-run traverses all 24 tables, reports fixture deltas, and mutates nothing", %{
    actor: actor
  } do
    expected_tables = MapSet.new(StrandedRowInventory.reassignable_entries(), & &1.table)
    assert MapSet.size(expected_tables) == 24

    assert {:ok, baseline} =
             run_until_complete(%{
               "mode" => "dry_run",
               "batch_size" => 50,
               "max_batches_per_job" => 50,
               "pause_ms" => 0
             })

    fx = seed_repair_fixture(actor)

    assert {:ok, report} =
             run_until_complete(%{
               "mode" => "dry_run",
               "batch_size" => 2,
               "max_batches_per_job" => 50,
               "pause_ms" => 0
             })

    assert report.mode == :dry_run
    assert report.status == :completed
    assert report.total_repaired == 0
    assert MapSet.new(Map.keys(report.tables)) == expected_tables

    # Both alert_move_id and superseded_alert_id sit on dev_a and resolve to dev_c.
    assert delta(report, baseline, "platform.alerts", :candidates) == 2
    assert delta(report, baseline, "platform.alerts", :cycles) == 1
    assert delta(report, baseline, "platform.alerts", :skipped_non_live_terminal) == 1
    assert report.tables["platform.alerts"].repaired == 0

    assert delta(report, baseline, "platform.anomaly_episodes", :candidates) == 2
    assert delta(report, baseline, "platform.interface_settings", :candidates) == 2
    assert delta(report, baseline, "platform.discovered_interfaces", :candidates) == 2
    assert delta(report, baseline, "platform.stateful_alert_rule_states", :candidates) == 2
    assert delta(report, baseline, "platform.device_alias_states", :candidates) == 4
    assert delta(report, baseline, "platform.device_availability_evidence", :candidates) == 1

    # Confirm zero database mutations occurred.
    assert fetch_alert_device(fx.alert_move_id) == fx.dev_a.uid
    assert fetch_alert_device(fx.superseded_alert_id) == fx.dev_a.uid
    assert fetch_episode_device(fx.ep_purged_id) == fx.purged_uid
    assert count_rows("platform.interface_settings", "device_id", fx.dev_a.uid) == 2
    assert count_rows("platform.discovered_interfaces", "device_id", fx.dev_a.uid) == 2
    assert fetch_alert_status(fx.superseded_alert_id) == "pending"
    assert fetch_alias_state(fx.archived_move_id) == {"archived", fx.dev_a.uid}
    assert fetch_alias_state(fx.alias_collide_loser_id) == {"confirmed", fx.dev_a.uid}
  end

  test "confirmed apply repairs chains, resolves collisions, bumps identity_revision, and skips unsafe merges",
       %{actor: actor} do
    fx = seed_repair_fixture(actor)
    rev_before = fetch_identity_revision(fx.dev_c.uid)

    assert {:ok, report} =
             run_until_complete(%{
               "mode" => "apply",
               "confirm_apply" => true,
               "batch_size" => 1,
               "max_batches_per_job" => 50,
               "pause_ms" => 0
             })

    assert report.mode == :apply
    assert report.status == :completed
    assert report.total_repaired >= 1

    # Multi-hop A -> B -> C alert, identifier, and purged P -> B -> C episode moved to live C.
    assert fetch_alert_device(fx.alert_move_id) == fx.dev_c.uid
    assert fetch_episode_device(fx.ep_move_id) == fx.dev_c.uid
    assert fetch_episode_device(fx.ep_purged_id) == fx.dev_c.uid

    assert fetch_single_value(
             "SELECT device_id FROM platform.device_identifiers WHERE id = $1",
             [fx.mac_ident_id]
           ) == fx.dev_c.uid

    assert fetch_identity_revision(fx.dev_c.uid) > rev_before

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
    assert fetch_alias_state(fx.archived_move_id) == {"archived", fx.dev_c.uid}
    assert fetch_alias_state(fx.replaced_move_id) == {"replaced", fx.dev_c.uid}
    assert fetch_alias_state(fx.archived_collision_id) == {"archived", fx.dev_a.uid}

    # device_availability_evidence: newer observation from A wins on survivor C.
    assert count_rows("platform.device_availability_evidence", "device_uid", fx.dev_a.uid) == 0
    assert fetch_evidence_state(fx.dev_c.uid, fx.ev_source_kind) == "up"
  end

  test "stateful_alert_rule_states repairs independent dual-column redirects and counts distinct row IDs",
       %{actor: actor} do
    assert {:ok, baseline} =
             run_until_complete(%{
               "mode" => "dry_run",
               "batch_size" => 50,
               "max_batches_per_job" => 50,
               "pause_ms" => 0
             })

    restored = create_device(actor, "dual-restored")
    merged_a = create_device(actor, "dual-merged-a")
    survivor_c = create_device(actor, "dual-survivor-c")
    merged_b = create_device(actor, "dual-merged-b")
    survivor_d = create_device(actor, "dual-survivor-d")

    rev_event_id = insert_merge(restored.uid, survivor_c.uid)
    insert_unmerge(survivor_c.uid, restored.uid, rev_event_id)

    tombstone_device(merged_a, "merged", actor)
    insert_merge(merged_a.uid, survivor_c.uid)
    tombstone_device(merged_b, "merged", actor)
    insert_merge(merged_b.uid, survivor_d.uid)

    rule_id = insert_stateful_rule()

    masked_state_id =
      insert_rule_state(
        rule_id,
        "device_id=#{restored.uid}|kind=masked",
        merged_b.uid,
        nil
      )

    dual_state_id =
      insert_rule_state(
        rule_id,
        "device_id=#{merged_a.uid}|kind=dual",
        merged_b.uid,
        nil
      )

    assert {:ok, report} =
             run_until_complete(%{
               "mode" => "apply",
               "confirm_apply" => true,
               "batch_size" => 50,
               "max_batches_per_job" => 50,
               "pause_ms" => 0
             })

    assert report.status == :completed
    assert delta(report, baseline, "platform.stateful_alert_rule_states", :candidates) == 2
    assert report.tables["platform.stateful_alert_rule_states"].repaired >= 2

    assert fetch_single_value(
             "SELECT group_key FROM platform.stateful_alert_rule_states WHERE id = $1::text::uuid",
             [masked_state_id]
           ) == "device_id=#{restored.uid}|kind=masked"

    assert fetch_single_value(
             "SELECT group_values->>'device_id' FROM platform.stateful_alert_rule_states WHERE id = $1::text::uuid",
             [masked_state_id]
           ) == survivor_d.uid

    assert fetch_single_value(
             "SELECT group_key FROM platform.stateful_alert_rule_states WHERE id = $1::text::uuid",
             [dual_state_id]
           ) == "device_id=#{survivor_c.uid}|kind=dual"

    assert fetch_single_value(
             "SELECT group_values->>'device_id' FROM platform.stateful_alert_rule_states WHERE id = $1::text::uuid",
             [dual_state_id]
           ) == survivor_d.uid
  end

  test "declarative_check_instances preserves service target keys when multiple services share a merged device",
       %{actor: actor} do
    src = create_device(actor, "dc-src")
    dst = create_device(actor, "dc-dst")
    tombstone_device(src, "merged", actor)
    insert_merge(src.uid, dst.uid)

    check_id = Ecto.UUID.generate()
    tag = System.unique_integer([:positive])

    Repo.query!(
      """
      INSERT INTO platform.declarative_checks (id, slug, name, template_fingerprint)
      VALUES ($1::text::uuid, $2, $3, '0000000000000000000000000000000000000000000000000000000000000001')
      """,
      [check_id, "repair-dc-#{tag}", "Repair DC #{tag}"]
    )

    inst_1 = Ecto.UUID.generate()
    inst_2 = Ecto.UUID.generate()

    for {inst_id, target_key} <- [
          {inst_1, "service:svc-1-#{tag}"},
          {inst_2, "service:svc-2-#{tag}"}
        ] do
      Repo.query!(
        """
        INSERT INTO platform.declarative_check_instances
          (id, check_id, target_key, target_kind, device_uid, verdict, status, evaluated_at, changed_at)
        VALUES (
          $1::text::uuid,
          $2::text::uuid,
          $3,
          'service_target',
          $4,
          'healthy',
          'healthy',
          (now() AT TIME ZONE 'utc'),
          (now() AT TIME ZONE 'utc')
        )
        """,
        [inst_id, check_id, target_key, src.uid]
      )
    end

    assert {:ok, report} =
             run_until_complete(%{
               "mode" => "apply",
               "confirm_apply" => true,
               "batch_size" => 50,
               "max_batches_per_job" => 50,
               "pause_ms" => 0
             })

    assert report.status == :completed

    assert fetch_single_value(
             "SELECT target_key || ':' || device_uid FROM platform.declarative_check_instances WHERE id = $1::text::uuid",
             [inst_1]
           ) == "service:svc-1-#{tag}:#{dst.uid}"

    assert fetch_single_value(
             "SELECT target_key || ':' || device_uid FROM platform.declarative_check_instances WHERE id = $1::text::uuid",
             [inst_2]
           ) == "service:svc-2-#{tag}:#{dst.uid}"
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
               "batch_size" => 1,
               "max_batches_per_job" => 1,
               "pause_ms" => 0
             })

    assert first.status == :paused
    assert map_size(first.cursor) + length(first.completed_tables) >= 1

    assert {:ok, final} =
             run_until_complete(%{
               "mode" => "apply",
               "confirm_apply" => true,
               "batch_size" => 1,
               "max_batches_per_job" => 1,
               "pause_ms" => 0,
               "cursor" => first.cursor,
               "completed_tables" => first.completed_tables
             })

    assert final.status == :completed
    assert Enum.all?(ids, &(fetch_alert_device(&1) == dst.uid))
  end

  test "anchor-guarded device_identifiers and ocsf_agents skip conflicting moves in dry-run and apply",
       %{actor: actor} do
    assert {:ok, baseline} =
             run_until_complete(%{
               "mode" => "dry_run",
               "batch_size" => 50,
               "max_batches_per_job" => 50,
               "pause_ms" => 0
             })

    src = create_device(actor, "anchor-src")
    dst = create_device(actor, "anchor-dst")
    agent_uid = "agent-repair-#{System.unique_integer([:positive])}"
    other_agent_uid = "agent-other-#{System.unique_integer([:positive])}"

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

    ident_id = insert_device_identifier(src.uid, "agent_id", agent_uid)

    %{rows: [[archive_id]]} =
      Repo.query!(
        """
        INSERT INTO platform.device_identifier_archive (id, device_id, identifier_type, identifier_value, archive_reason)
        VALUES (nextval('platform.device_identifiers_id_seq'), $1, 'agent_id', $2, 'synthetic_test')
        RETURNING id
        """,
        [src.uid, agent_uid]
      )

    Repo.query!(
      "INSERT INTO platform.ocsf_agents (uid, device_uid) VALUES ($1, $2)",
      [agent_uid, src.uid]
    )

    assert {:ok, dry_report} =
             run_until_complete(%{
               "mode" => "dry_run",
               "batch_size" => 50,
               "max_batches_per_job" => 50,
               "pause_ms" => 0
             })

    assert delta(dry_report, baseline, "platform.device_identifiers", :candidates) == 0

    assert delta(dry_report, baseline, "platform.device_identifiers", :skipped_anchor_blocked) ==
             1

    assert dry_report.tables["platform.device_identifiers"].repaired == 0
    assert delta(dry_report, baseline, "platform.device_identifier_archive", :candidates) == 0

    assert delta(
             dry_report,
             baseline,
             "platform.device_identifier_archive",
             :skipped_anchor_blocked
           ) == 1

    assert dry_report.tables["platform.device_identifier_archive"].repaired == 0
    assert delta(dry_report, baseline, "platform.ocsf_agents", :candidates) == 0
    assert delta(dry_report, baseline, "platform.ocsf_agents", :skipped_anchor_blocked) == 1
    assert dry_report.tables["platform.ocsf_agents"].repaired == 0

    assert {:ok, report} =
             run_until_complete(%{
               "mode" => "apply",
               "confirm_apply" => true,
               "batch_size" => 50,
               "max_batches_per_job" => 50,
               "pause_ms" => 0
             })

    assert delta(report, baseline, "platform.device_identifiers", :skipped_anchor_blocked) == 1

    assert delta(report, baseline, "platform.device_identifier_archive", :skipped_anchor_blocked) ==
             1

    assert delta(report, baseline, "platform.ocsf_agents", :skipped_anchor_blocked) == 1

    assert fetch_single_value(
             "SELECT device_id FROM platform.device_identifiers WHERE id = $1",
             [ident_id]
           ) == src.uid

    assert fetch_single_value(
             "SELECT device_id FROM platform.device_identifier_archive WHERE id = $1",
             [archive_id]
           ) == src.uid

    assert fetch_single_value(
             "SELECT device_uid FROM platform.ocsf_agents WHERE uid = $1",
             [agent_uid]
           ) == src.uid
  end

  test "live device_identifiers agent_id rows evaluate in strict id order across sources and continuations",
       %{actor: actor} do
    assert {:ok, baseline} =
             run_until_complete(%{
               "mode" => "dry_run",
               "batch_size" => 500,
               "max_batches_per_job" => 50,
               "pause_ms" => 0
             })

    # src_z sorts AFTER src_a lexicographically, but its row gets the lower id.
    src_z = create_device(actor, "seq-z-src")
    src_a = create_device(actor, "seq-a-src")
    dst = create_device(actor, "seq-dst")
    home_y = create_device(actor, "seq-home-y")
    agent_x = "agent-seq-x-#{System.unique_integer([:positive])}"
    agent_y = "agent-seq-y-#{System.unique_integer([:positive])}"

    # dst intentionally starts with no agent identity; Y is anchored on live home_y.
    Repo.query!("UPDATE platform.ocsf_devices SET agent_id = $2 WHERE uid = $1", [
      home_y.uid,
      agent_y
    ])

    tombstone_device(src_z, "merged", actor)
    tombstone_device(src_a, "merged", actor)
    insert_merge(src_z.uid, dst.uid)
    insert_merge(src_a.uid, dst.uid)

    ident_x_id = insert_device_identifier(src_z.uid, "agent_id", agent_x)
    ident_y_id = insert_device_identifier(src_a.uid, "agent_id", agent_y)
    assert ident_x_id < ident_y_id

    Repo.query!(
      """
      INSERT INTO platform.device_identifier_archive (id, device_id, identifier_type, identifier_value, archive_reason)
      VALUES (nextval('platform.device_identifiers_id_seq'), $1, 'agent_id', $2, 'synthetic_test')
      """,
      [src_a.uid, agent_y]
    )

    Repo.query!(
      "INSERT INTO platform.ocsf_agents (uid, device_uid) VALUES ($1, $2)",
      [agent_y, src_a.uid]
    )

    assert {:ok, dry_report} =
             run_until_complete(%{
               "mode" => "dry_run",
               "batch_size" => 1,
               "max_batches_per_job" => 1,
               "pause_ms" => 0
             })

    assert delta(dry_report, baseline, "platform.device_identifiers", :candidates) == 1

    assert delta(dry_report, baseline, "platform.device_identifiers", :skipped_anchor_blocked) ==
             1

    assert {:ok, apply_report} =
             run_until_complete(%{
               "mode" => "apply",
               "confirm_apply" => true,
               "batch_size" => 500,
               "max_batches_per_job" => 50,
               "pause_ms" => 0
             })

    assert delta(apply_report, baseline, "platform.device_identifiers", :candidates) == 1

    assert delta(apply_report, baseline, "platform.device_identifiers", :skipped_anchor_blocked) ==
             1

    for report <- [dry_report, apply_report],
        table <- ["platform.device_identifier_archive", "platform.ocsf_agents"] do
      assert delta(report, baseline, table, :skipped_anchor_blocked) == 1
      assert delta(report, baseline, table, :candidates) == 0
    end

    assert fetch_single_value(
             "SELECT device_id FROM platform.device_identifiers WHERE id = $1",
             [ident_x_id]
           ) == dst.uid

    assert fetch_single_value(
             "SELECT device_id FROM platform.device_identifiers WHERE id = $1",
             [ident_y_id]
           ) == src_a.uid
  end

  test "declarative_check_instances repairs target_key device:<uid> even when device_uid is NULL",
       %{actor: actor} do
    src = create_device(actor, "dc-tk-src")
    dst = create_device(actor, "dc-tk-dst")
    tombstone_device(src, "merged", actor)
    insert_merge(src.uid, dst.uid)

    check_id = Ecto.UUID.generate()
    tag = System.unique_integer([:positive])

    Repo.query!(
      """
      INSERT INTO platform.declarative_checks (id, slug, name, template_fingerprint)
      VALUES ($1::text::uuid, $2, $3, '0000000000000000000000000000000000000000000000000000000000000002')
      """,
      [check_id, "repair-dc-tk-#{tag}", "Repair DC TK #{tag}"]
    )

    inst_id = Ecto.UUID.generate()

    Repo.query!(
      """
      INSERT INTO platform.declarative_check_instances
        (id, check_id, target_key, target_kind, device_uid, verdict, status, evaluated_at, changed_at)
      VALUES (
        $1::text::uuid,
        $2::text::uuid,
        $3,
        'device',
        NULL,
        'healthy',
        'healthy',
        (now() AT TIME ZONE 'utc'),
        (now() AT TIME ZONE 'utc')
      )
      """,
      [inst_id, check_id, "device:#{src.uid}"]
    )

    assert {:ok, dry_report} =
             run_until_complete(%{
               "mode" => "dry_run",
               "batch_size" => 50,
               "max_batches_per_job" => 50,
               "pause_ms" => 0
             })

    assert dry_report.tables["platform.declarative_check_instances"].candidates >= 1

    assert fetch_single_value(
             "SELECT target_key FROM platform.declarative_check_instances WHERE id = $1::text::uuid",
             [inst_id]
           ) == "device:#{src.uid}"

    assert {:ok, apply_report} =
             run_until_complete(%{
               "mode" => "apply",
               "confirm_apply" => true,
               "batch_size" => 50,
               "max_batches_per_job" => 50,
               "pause_ms" => 0
             })

    assert apply_report.status == :completed

    assert fetch_single_value(
             "SELECT target_key FROM platform.declarative_check_instances WHERE id = $1::text::uuid",
             [inst_id]
           ) == "device:#{dst.uid}"

    assert fetch_single_value(
             "SELECT device_uid FROM platform.declarative_check_instances WHERE id = $1::text::uuid",
             [inst_id]
           ) == nil
  end

  test "declarative check reassign helpers reject actors lacking declarative_checks.manage" do
    viewer = %{
      id: Ecto.UUID.generate(),
      role: :viewer,
      permissions: MapSet.new(["declarative_checks.view"])
    }

    assert {:error, %Forbidden{}} =
             ServiceRadar.DeclarativeChecks.DeclarativeCheckInstance.reassign_device_with_ids(
               "sr:repair-auth-a",
               "sr:repair-auth-b",
               actor: viewer
             )

    assert {:error, %Forbidden{}} =
             ServiceRadar.DeclarativeChecks.DeclarativeCheckEdgeObservation.reassign_device_with_ids(
               "sr:repair-auth-a",
               "sr:repair-auth-b",
               actor: viewer
             )
  end

  test "IdentityMaintenanceScheduler tick schedules maintenance workers without enqueueing IdentityStrandedRowRepair" do
    assert ObanSupport.available?()
    prefix = ObanSupport.prefix()

    maintenance_workers = [
      "ServiceRadar.Infrastructure.AgentCertExpiryMonitor",
      "ServiceRadar.Inventory.AgentLinkRepairWorker",
      "ServiceRadar.Inventory.DeviceIdentifierGcWorker"
    ]

    repair_worker = "ServiceRadar.Inventory.IdentityStrandedRowRepair"

    Repo.query!(
      "DELETE FROM #{prefix}.oban_jobs WHERE worker = ANY($1::text[])",
      [[repair_worker | maintenance_workers]]
    )

    assert {:noreply, %{}} = IdentityMaintenanceScheduler.handle_info(:ensure_jobs, %{})

    scheduled_count =
      fetch_single_value(
        "SELECT count(*) FROM #{prefix}.oban_jobs WHERE worker = ANY($1::text[])",
        [maintenance_workers]
      )

    assert scheduled_count >= 1

    assert fetch_single_value(
             "SELECT count(*) FROM #{prefix}.oban_jobs WHERE worker = $1",
             [repair_worker]
           ) == 0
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

    n = System.unique_integer([:positive])
    mac = "02:00:00:00:#{hex_byte(div(n, 256))}:#{hex_byte(n)}"
    mac_ident_id = insert_device_identifier(dev_a.uid, "mac", mac)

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
    archived_move_id = insert_alias_state(dev_a.uid, "192.0.2.12", "archived")
    replaced_move_id = insert_alias_state(dev_a.uid, "192.0.2.13", "replaced")
    archived_collision_id = insert_alias_state(dev_a.uid, "192.0.2.14", "archived")
    insert_alias_state(dev_c.uid, "192.0.2.14", "detected")
    insert_alias_state(dev_a.uid, "192.0.2.15", "replaced")
    insert_alias_state(dev_c.uid, "192.0.2.15", "confirmed")

    ev_source_kind = "synthetic_repair_#{System.unique_integer([:positive])}"
    insert_evidence(dev_c.uid, ev_source_kind, "down", ~N[2026-01-01 00:00:00])
    insert_evidence(dev_a.uid, ev_source_kind, "up", ~N[2026-01-02 00:00:00])

    %{
      dev_a: dev_a,
      dev_b: dev_b,
      dev_c: dev_c,
      purged_uid: purged_uid,
      dev_cycle_x: dev_cycle_x,
      dev_non_live_src: dev_non_live_src,
      dev_reversed: dev_reversed,
      mac_ident_id: mac_ident_id,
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
      archived_move_id: archived_move_id,
      replaced_move_id: replaced_move_id,
      archived_collision_id: archived_collision_id,
      ev_source_kind: ev_source_kind
    }
  end

  defp hex_byte(n) do
    n |> rem(256) |> Integer.to_string(16) |> String.downcase() |> String.pad_leading(2, "0")
  end

  defp run_until_complete(args) do
    case IdentityStrandedRowRepair.run(args) do
      {:ok, %{status: :completed} = report} ->
        {:ok, report}

      {:ok, %{status: :paused} = report} ->
        next_args =
          args
          |> Map.put("cursor", report.cursor)
          |> Map.put("completed_tables", report.completed_tables)

        next_args =
          if Map.get(args, "mode", "dry_run") == "dry_run" and
               map_size(report.simulated_live_agent_ids) > 0 do
            Map.put(next_args, "simulated_live_agent_ids", report.simulated_live_agent_ids)
          else
            Map.delete(next_args, "simulated_live_agent_ids")
          end

        next_args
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

  defp insert_device_identifier(device_uid, identifier_type, identifier_value) do
    %{rows: [[id]]} =
      Repo.query!(
        """
        INSERT INTO platform.device_identifiers (device_id, identifier_type, identifier_value)
        VALUES ($1, $2, $3)
        RETURNING id
        """,
        [device_uid, identifier_type, identifier_value]
      )

    id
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

  defp fetch_identity_revision(uid),
    do:
      fetch_single_value("SELECT identity_revision FROM platform.ocsf_devices WHERE uid = $1", [
        uid
      ])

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
