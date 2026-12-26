defmodule ServiceRadar.Inventory.IdentityReconcilerMergeTest do
  @moduledoc """
  Integration coverage for merge behavior with interface observations.
  """

  use ServiceRadar.DataCase, async: false

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Inventory.Device
  alias ServiceRadar.Inventory.EndpointInventoryFleetOrdinal
  alias ServiceRadar.Inventory.IdentityReconciler
  alias ServiceRadar.Inventory.Interface
  alias ServiceRadar.Inventory.MergeAudit
  alias ServiceRadar.Repo
  alias ServiceRadar.TestSupport

  require Ash.Query

  @moduletag :integration

  setup_all do
    TestSupport.start_core!()
    :ok
  end

  setup do
    actor = SystemActor.system(:identity_reconciler_merge_test)
    handler_id = "identity-reconciler-merge-test-#{System.unique_integer([:positive])}"

    :ok =
      :telemetry.attach_many(
        handler_id,
        [
          [:serviceradar, :identity_reconciler, :merge, :executed],
          [:serviceradar, :identity_reconciler, :merge, :failed]
        ],
        fn event, measurements, metadata, pid ->
          send(pid, {:telemetry_event, event, measurements, metadata})
        end,
        self()
      )

    on_exit(fn ->
      :telemetry.detach(handler_id)
    end)

    {:ok, actor: actor}
  end

  test "merge reassigns interface observations and drops duplicates", %{actor: actor} do
    from_uid = "sr:" <> Ecto.UUID.generate()
    to_uid = "sr:" <> Ecto.UUID.generate()

    assert {:ok, _from_device} = create_device(actor, from_uid, "merge-from")
    assert {:ok, _to_device} = create_device(actor, to_uid, "merge-to")

    timestamp = DateTime.truncate(DateTime.utc_now(), :second)
    earlier = DateTime.shift(timestamp, minute: -1)

    assert {:ok, _} = create_interface(actor, to_uid, timestamp, "ifindex:1", 1, "eth0")
    assert {:ok, _} = create_interface(actor, from_uid, timestamp, "ifindex:1", 1, "eth0")
    assert {:ok, _} = create_interface(actor, from_uid, earlier, "ifindex:2", 2, "eth1")

    assert :ok = IdentityReconciler.merge_devices(from_uid, to_uid, actor: actor)

    assert_receive {:telemetry_event, [:serviceradar, :identity_reconciler, :merge, :executed],
                    %{count: 1}, telemetry_metadata}

    assert telemetry_metadata.reason == "identity_resolution"
    assert telemetry_metadata.manual_override == false
    assert telemetry_metadata.from_device_id == from_uid
    assert telemetry_metadata.to_device_id == to_uid

    assert {:error, _} = Device.get_by_uid(from_uid, false, actor: actor)
    assert {:ok, _} = Device.get_by_uid(to_uid, false, actor: actor)

    assert {:ok, interfaces} = list_interfaces(actor, to_uid)
    assert length(interfaces) == 2

    assert Enum.any?(interfaces, fn iface ->
             iface.interface_uid == "ifindex:1" and iface.timestamp == timestamp
           end)

    assert Enum.any?(interfaces, fn iface ->
             iface.interface_uid == "ifindex:2" and iface.timestamp == earlier
           end)

    assert {:ok, []} = list_interfaces(actor, from_uid)
  end

  test "merge reassigns interface settings, preserves ids and threshold states, and keeps survivor on collision",
       %{actor: actor} do
    from_uid = "sr:" <> Ecto.UUID.generate()
    to_uid = "sr:" <> Ecto.UUID.generate()
    now = DateTime.truncate(DateTime.utc_now(), :microsecond)

    assert {:ok, _} =
             create_device(actor, from_uid, "iface-merge-from.example.com", %{ip: "192.0.2.10"})

    assert {:ok, _} =
             create_device(actor, to_uid, "iface-merge-to.example.com", %{ip: "192.0.2.11"})

    survivor_id =
      insert_interface_setting!(to_uid, "ifindex:1", %{
        threshold_enabled: true,
        threshold_metric: "utilization",
        threshold_value: 90,
        threshold_comparison: "gte",
        tags: ["survivor"]
      })

    losing_id =
      insert_interface_setting!(from_uid, "ifindex:1", %{
        threshold_enabled: true,
        threshold_metric: "errors",
        threshold_value: 10,
        threshold_comparison: "gt",
        tags: ["losing"]
      })

    moved_id =
      insert_interface_setting!(from_uid, "ifindex:2", %{
        threshold_enabled: true,
        threshold_metric: "utilization",
        threshold_value: 80,
        threshold_comparison: "gt",
        tags: ["uplink"]
      })

    insert_threshold_state!(survivor_id, "ifInOctets", now)
    insert_threshold_state!(losing_id, "ifInErrors", now)
    insert_threshold_state!(moved_id, "ifInOctets", now)

    assert :ok = IdentityReconciler.merge_devices(from_uid, to_uid, actor: actor)

    assert %{rows: []} =
             Repo.query!("SELECT id FROM platform.interface_settings WHERE device_id = $1", [
               from_uid
             ])

    assert %{rows: survivor_rows} =
             Repo.query!(
               """
               SELECT interface_uid, id, threshold_metric, threshold_value,
                      threshold_comparison, tags
               FROM platform.interface_settings
               WHERE device_id = $1
               ORDER BY interface_uid
               """,
               [to_uid]
             )

    assert [
             ["ifindex:1", ^survivor_id, "utilization", 90, "gte", ["survivor"]],
             ["ifindex:2", ^moved_id, "utilization", 80, "gt", ["uplink"]]
           ] = survivor_rows

    assert %{rows: state_rows} =
             Repo.query!(
               """
               SELECT interface_settings_id, metric_name
               FROM platform.interface_threshold_states
               WHERE interface_settings_id = ANY($1::uuid[])
               ORDER BY interface_settings_id, metric_name
               """,
               [[survivor_id, losing_id, moved_id]]
             )

    assert Enum.sort(state_rows) ==
             Enum.sort([[survivor_id, "ifInOctets"], [moved_id, "ifInOctets"]])
  end

  test "merge reassigns open, cleared, and stale_closed anomaly episodes to the survivor",
       %{actor: actor} do
    from_uid = "sr:" <> Ecto.UUID.generate()
    to_uid = "sr:" <> Ecto.UUID.generate()
    other_uid = "sr:" <> Ecto.UUID.generate()
    now = DateTime.truncate(DateTime.utc_now(), :microsecond)

    assert {:ok, _} =
             create_device(actor, from_uid, "ep-merge-from.example.com", %{ip: "192.0.2.20"})

    assert {:ok, _} =
             create_device(actor, to_uid, "ep-merge-to.example.com", %{ip: "192.0.2.21"})

    open_ep = insert_anomaly_episode!(from_uid, "open", now)
    cleared_ep = insert_anomaly_episode!(from_uid, "cleared", now)
    stale_closed_ep = insert_anomaly_episode!(from_uid, "stale_closed", now)
    other_ep = insert_anomaly_episode!(other_uid, "open", now)

    assert :ok = IdentityReconciler.merge_devices(from_uid, to_uid, actor: actor)

    assert %{rows: []} =
             Repo.query!(
               "SELECT episode_uid FROM platform.anomaly_episodes WHERE device_uid = $1",
               [
                 from_uid
               ]
             )

    assert %{rows: moved_rows} =
             Repo.query!(
               """
               SELECT episode_uid, device_uid, status
               FROM platform.anomaly_episodes
               WHERE episode_uid = ANY($1::text[])
               ORDER BY episode_uid
               """,
               [[open_ep, cleared_ep, stale_closed_ep, other_ep]]
             )

    assert Enum.sort(moved_rows) ==
             Enum.sort([
               [open_ep, to_uid, "open"],
               [cleared_ep, to_uid, "cleared"],
               [stale_closed_ep, to_uid, "stale_closed"],
               [other_ep, other_uid, "open"]
             ])
  end

  test "merge reassigns stateful alert rule states, handles composite keys and collisions, and keeps unrelated rows",
       %{actor: actor} do
    from_uid = "sr:" <> Ecto.UUID.generate()
    to_uid = "sr:" <> Ecto.UUID.generate()
    prefix_ext_uid = from_uid <> "-ext"
    third_uid = "sr:" <> Ecto.UUID.generate()
    now = DateTime.truncate(DateTime.utc_now(), :microsecond)

    standalone_rule_id = Ecto.UUID.generate()
    composite_rule_id = Ecto.UUID.generate()
    collision_rule_id = Ecto.UUID.generate()
    values_only_rule_id = Ecto.UUID.generate()

    assert {:ok, _} =
             create_device(actor, from_uid, "alert-state-from.example.com", %{ip: "192.0.2.30"})

    assert {:ok, _} =
             create_device(actor, to_uid, "alert-state-to.example.com", %{ip: "192.0.2.31"})

    standalone_alert_id = insert_alert!(from_uid, "Standalone open alert")
    survivor_alert_id = insert_alert!(to_uid, "Survivor open alert")
    losing_alert_id = insert_alert!(from_uid, "Losing colliding open alert")

    standalone_id =
      insert_stateful_alert_rule_state!(
        standalone_rule_id,
        "device_id=#{from_uid}",
        %{"device_id" => from_uid},
        %{
          window_seconds: 300,
          bucket_seconds: 60,
          current_bucket_start: now,
          bucket_counts: %{"0" => 4},
          last_seen_at: now,
          last_fired_at: now,
          last_notification_at: now,
          cooldown_until: DateTime.shift(now, minute: 5),
          alert_id: standalone_alert_id,
          first_seen_at: DateTime.shift(now, minute: -2),
          diagnostics: %{"last_reason" => "threshold"}
        }
      )

    composite_id =
      insert_stateful_alert_rule_state!(
        composite_rule_id,
        "region=east|device_id=#{from_uid}|service=api",
        %{"region" => "east", "device_id" => from_uid, "service" => "api"},
        %{current_bucket_start: now, bucket_counts: %{"0" => 2}}
      )

    prefix_ext_id =
      insert_stateful_alert_rule_state!(
        composite_rule_id,
        "device_id=#{prefix_ext_uid}",
        %{"device_id" => prefix_ext_uid},
        %{current_bucket_start: now, bucket_counts: %{"0" => 1}}
      )

    survivor_id =
      insert_stateful_alert_rule_state!(
        collision_rule_id,
        "region=west|device_id=#{to_uid}",
        %{"region" => "west", "device_id" => to_uid},
        %{current_bucket_start: now, bucket_counts: %{"0" => 9}, alert_id: survivor_alert_id}
      )

    losing_id =
      insert_stateful_alert_rule_state!(
        collision_rule_id,
        "region=west|device_id=#{from_uid}",
        %{"region" => "west", "device_id" => from_uid},
        %{current_bucket_start: now, bucket_counts: %{"0" => 3}, alert_id: losing_alert_id}
      )

    values_only_id =
      insert_stateful_alert_rule_state!(
        values_only_rule_id,
        "service=billing",
        %{"device_id" => from_uid, "service" => "billing"},
        %{current_bucket_start: now, bucket_counts: %{"0" => 5}}
      )

    unrelated_id =
      insert_stateful_alert_rule_state!(
        standalone_rule_id,
        "device_id=#{third_uid}",
        %{"device_id" => third_uid},
        %{current_bucket_start: now, bucket_counts: %{"0" => 7}}
      )

    assert :ok = IdentityReconciler.merge_devices(from_uid, to_uid, actor: actor)

    assert %{rows: rows} =
             Repo.query!(
               """
               SELECT id, rule_id, group_key, group_values, window_seconds, bucket_seconds,
                      bucket_counts, alert_id, diagnostics
               FROM platform.stateful_alert_rule_states
               WHERE id = ANY($1::uuid[])
               """,
               [
                 Enum.map(
                   [
                     standalone_id,
                     composite_id,
                     prefix_ext_id,
                     survivor_id,
                     losing_id,
                     values_only_id,
                     unrelated_id
                   ],
                   &Ecto.UUID.dump!/1
                 )
               ]
             )

    by_id =
      Map.new(rows, fn [
                         id,
                         rule_id,
                         group_key,
                         group_values,
                         window_seconds,
                         bucket_seconds,
                         bucket_counts,
                         alert_id,
                         diagnostics
                       ] ->
        {Ecto.UUID.cast!(id),
         %{
           rule_id: Ecto.UUID.cast!(rule_id),
           group_key: group_key,
           group_values: group_values,
           window_seconds: window_seconds,
           bucket_seconds: bucket_seconds,
           bucket_counts: bucket_counts,
           alert_id: if(alert_id, do: Ecto.UUID.cast!(alert_id)),
           diagnostics: diagnostics
         }}
      end)

    refute Map.has_key?(by_id, losing_id)

    assert %{
             rule_id: ^standalone_rule_id,
             group_key: standalone_key,
             group_values: %{"device_id" => ^to_uid},
             window_seconds: 300,
             bucket_seconds: 60,
             bucket_counts: %{"0" => 4},
             alert_id: ^standalone_alert_id,
             diagnostics: %{"last_reason" => "threshold"}
           } = Map.fetch!(by_id, standalone_id)

    assert standalone_key == "device_id=#{to_uid}"

    assert %{
             group_key: composite_key,
             group_values: %{"region" => "east", "device_id" => ^to_uid, "service" => "api"},
             bucket_counts: %{"0" => 2}
           } = Map.fetch!(by_id, composite_id)

    assert composite_key == "region=east|device_id=#{to_uid}|service=api"

    assert %{
             group_key: prefix_key,
             group_values: %{"device_id" => ^prefix_ext_uid},
             bucket_counts: %{"0" => 1}
           } = Map.fetch!(by_id, prefix_ext_id)

    assert prefix_key == "device_id=#{prefix_ext_uid}"

    assert %{
             group_key: survivor_key,
             group_values: %{"region" => "west", "device_id" => ^to_uid},
             bucket_counts: %{"0" => 9},
             alert_id: ^survivor_alert_id
           } = Map.fetch!(by_id, survivor_id)

    assert survivor_key == "region=west|device_id=#{to_uid}"

    assert %{
             group_key: "service=billing",
             group_values: %{"device_id" => ^to_uid, "service" => "billing"},
             bucket_counts: %{"0" => 5}
           } = Map.fetch!(by_id, values_only_id)

    assert %{
             group_key: unrelated_key,
             group_values: %{"device_id" => ^third_uid},
             bucket_counts: %{"0" => 7}
           } = Map.fetch!(by_id, unrelated_id)

    assert unrelated_key == "device_id=#{third_uid}"

    assert %{rows: alert_rows} =
             Repo.query!(
               """
               SELECT id, device_uid, status, resolved_at, resolved_by, resolution_note
               FROM platform.alerts
               WHERE id = ANY($1::uuid[])
               """,
               [
                 Enum.map(
                   [standalone_alert_id, survivor_alert_id, losing_alert_id],
                   &Ecto.UUID.dump!/1
                 )
               ]
             )

    alerts_by_id =
      Map.new(alert_rows, fn [id, device_uid, status, resolved_at, resolved_by, resolution_note] ->
        {Ecto.UUID.cast!(id),
         %{
           device_uid: device_uid,
           status: status,
           resolved_at: resolved_at,
           resolved_by: resolved_by,
           resolution_note: resolution_note
         }}
      end)

    assert %{
             status: "resolved",
             resolved_by: "system",
             resolved_at: losing_resolved_at,
             resolution_note: "Superseded by survivor snapshot during device merge"
           } = Map.fetch!(alerts_by_id, losing_alert_id)

    assert losing_resolved_at

    assert %{
             device_uid: ^to_uid,
             status: "pending",
             resolved_at: nil
           } = Map.fetch!(alerts_by_id, survivor_alert_id)

    assert %{
             device_uid: ^to_uid,
             status: "pending",
             resolved_at: nil
           } = Map.fetch!(alerts_by_id, standalone_alert_id)

    assert [resolve_job] = routing_jobs(losing_alert_id)
    assert resolve_job["queue"] == "notifications"
    assert resolve_job["args"]["lifecycle_reason"] == "resolve"
    assert resolve_job["args"]["alert_id"] == losing_alert_id
    assert Map.has_key?(resolve_job["args"], "step_number")
    assert Map.has_key?(resolve_job["args"], "dedupe_key")

    assert routing_jobs(survivor_alert_id) == []
    assert routing_jobs(standalone_alert_id) == []
  end

  test "merge preserves manual classification before combining provenance", %{actor: actor} do
    cases = [
      {["manual", "netbox"], "Switch", 10, ["armis"], "Tablet", 4, {"Switch", 10}},
      {["manual"], "Switch", 10, ["manual"], "Router", 12, {"Router", 12}},
      {["manual"], "Switch", 10, ["manual"], "Unknown", 0, {"Switch", 10}},
      {["manual"], " Unknown ", 0, ["armis"], "Tablet", 4, {"Tablet", 4}},
      {["netbox"], "Switch", 10, ["armis"], "Tablet", 4, {"Tablet", 4}}
    ]

    Enum.each(cases, fn {from_sources, from_type, from_type_id, to_sources, to_type, to_type_id,
                         expected} ->
      from_uid = "sr:" <> Ecto.UUID.generate()
      to_uid = "sr:" <> Ecto.UUID.generate()

      assert {:ok, _} =
               create_device(actor, from_uid, "source.example.com", %{
                 type: from_type,
                 type_id: from_type_id,
                 discovery_sources: from_sources
               })

      assert {:ok, _} =
               create_device(actor, to_uid, "survivor.example.com", %{
                 type: to_type,
                 type_id: to_type_id,
                 discovery_sources: to_sources
               })

      assert :ok =
               IdentityReconciler.merge_devices(from_uid, to_uid,
                 actor: actor,
                 reason: "sync_ip_hostname_agreement"
               )

      assert {:ok, survivor} = Device.get_by_uid(to_uid, false, actor: actor)
      assert {survivor.type, survivor.type_id} == expected

      assert Enum.sort(survivor.discovery_sources) ==
               Enum.sort(Enum.uniq(from_sources ++ to_sources))

      assert {:error, _} = Device.get_by_uid(from_uid, false, actor: actor)
    end)
  end

  test "manual merge reason emits manual override telemetry", %{actor: actor} do
    from_uid = "sr:" <> Ecto.UUID.generate()
    to_uid = "sr:" <> Ecto.UUID.generate()

    assert {:ok, _from_device} = create_device(actor, from_uid, "merge-from-manual")
    assert {:ok, _to_device} = create_device(actor, to_uid, "merge-to-manual")

    assert :ok =
             IdentityReconciler.merge_devices(from_uid, to_uid,
               actor: actor,
               reason: "manual_merge"
             )

    assert_receive {:telemetry_event, [:serviceradar, :identity_reconciler, :merge, :executed],
                    %{count: 1}, telemetry_metadata}

    assert telemetry_metadata.reason == "manual_merge"
    assert telemetry_metadata.manual_override == true
  end

  test "merge preserves source tags, metadata, and discovery sources on the survivor", %{
    actor: actor
  } do
    from_uid = "sr:" <> Ecto.UUID.generate()
    to_uid = "sr:" <> Ecto.UUID.generate()

    assert {:ok, _from_device} =
             create_device(actor, from_uid, "merge-facts-from", %{
               ip: "203.0.113.238",
               tags: %{"kiosk" => true, "owner" => "source"},
               metadata: %{"csv_import" => true, "authority" => "source"},
               discovery_sources: ["manual", "sweep"]
             })

    assert {:ok, _to_device} =
             create_device(actor, to_uid, "merge-facts-to", %{
               ip: "203.0.113.240",
               tags: %{"managed" => true, "owner" => "survivor"},
               metadata: %{"armis_device_id" => "7013", "authority" => "survivor"},
               discovery_sources: ["armis", "sweep"]
             })

    assert :ok =
             IdentityReconciler.merge_devices(from_uid, to_uid,
               actor: actor,
               reason: "manual_merge"
             )

    assert {:ok, survivor} = Device.get_by_uid(to_uid, false, actor: actor)

    assert survivor.tags == %{
             "managed" => true,
             "owner" => "survivor",
             "kiosk" => true
           }

    assert survivor.metadata == %{
             "type_manually_set" => false,
             "armis_device_id" => "7013",
             "authority" => "survivor",
             "csv_import" => true
           }

    assert Enum.sort(survivor.discovery_sources) == ["armis", "manual", "sweep"]
  end

  test "merge drops guest-shaped and source-only metadata from survivor and records it under merge audit",
       %{actor: actor} do
    from_uid = "sr:" <> Ecto.UUID.generate()
    to_uid = "sr:" <> Ecto.UUID.generate()

    assert {:ok, _guest_duplicate} =
             create_device(actor, from_uid, "pve01.lab.example", %{
               metadata: %{
                 "csv_import" => true,
                 "device_id" => from_uid,
                 "hypervisor_guest_type" => "qemu",
                 "hypervisor_vmid" => 155,
                 "integration_id" => "proxmox:v2:lab-cluster:qemu:155",
                 "source" => "proxmox-candidate"
               },
               discovery_sources: ["proxmox", "sweep"]
             })

    assert {:ok, _node_survivor} =
             create_device(actor, to_uid, "pve01.lab.example", %{
               metadata: %{
                 "device_role" => "hypervisor",
                 "hypervisor_provider" => "proxmox",
                 "hypervisor_provider_ref" => "proxmox:v2:lab-cluster:node:pve01",
                 "integration_id" => "proxmox:v2:lab-cluster:node:pve01",
                 "integration_type" => "hypervisor"
               },
               discovery_sources: ["proxmox"]
             })

    assert :ok =
             IdentityReconciler.merge_devices(from_uid, to_uid,
               actor: actor,
               reason: "proxmox_dedupe"
             )

    assert {:ok, survivor} = Device.get_by_uid(to_uid, false, actor: actor)

    assert survivor.metadata == %{
             "csv_import" => true,
             "device_role" => "hypervisor",
             "hypervisor_provider" => "proxmox",
             "hypervisor_provider_ref" => "proxmox:v2:lab-cluster:node:pve01",
             "integration_id" => "proxmox:v2:lab-cluster:node:pve01",
             "integration_type" => "hypervisor",
             "type_manually_set" => false
           }

    assert {:ok, [audit]} = MergeAudit.get_merged_to(from_uid, actor: actor)

    assert audit.details["dropped_source_metadata"] == %{
             "device_id" => from_uid,
             "hypervisor_guest_type" => "qemu",
             "hypervisor_vmid" => 155,
             "integration_id" => "proxmox:v2:lab-cluster:qemu:155",
             "source" => "proxmox-candidate"
           }
  end

  test "merge reassigns endpoint inventory rows and tombstones dead ordinal", %{actor: actor} do
    from_uid = "sr:" <> Ecto.UUID.generate()
    to_uid = "sr:" <> Ecto.UUID.generate()
    agent_id = "agent-merge-#{System.unique_integer([:positive])}"

    assert {:ok, _from_device} = create_device(actor, from_uid, "merge-from-inventory")
    assert {:ok, _to_device} = create_device(actor, to_uid, "merge-to-inventory")

    assert {:ok, from_ordinal} = EndpointInventoryFleetOrdinal.ensure_allocated(from_uid)
    assert {:ok, to_ordinal} = EndpointInventoryFleetOrdinal.ensure_allocated(to_uid)

    assert %{scan_ref: _scan_ref} =
             insert_endpoint_inventory_rows!(from_uid, agent_id, "nginx-merge")

    assert :ok = IdentityReconciler.merge_devices(from_uid, to_uid, actor: actor)

    assert table_device_count("endpoint_inventory_scans", from_uid) == 0
    assert table_device_count("endpoint_inventory_artifacts", from_uid) == 0
    assert table_device_count("endpoint_inventory_packages", from_uid) == 0

    assert table_device_count("endpoint_inventory_scans", to_uid) == 1
    assert table_device_count("endpoint_inventory_artifacts", to_uid) == 1
    assert table_device_count("endpoint_inventory_packages", to_uid) == 1

    assert EndpointInventoryFleetOrdinal.ordinal_for(to_uid) == to_ordinal
    assert %{ordinal: ^from_ordinal, tombstoned: true} = fleet_ordinal_row(from_uid)
  end

  test "backfills null endpoint inventory rows when an agent gets a canonical device uid", %{
    actor: actor
  } do
    device_uid = "sr:" <> Ecto.UUID.generate()
    agent_id = "agent-backfill-#{System.unique_integer([:positive])}"

    assert {:ok, _device} = create_device(actor, device_uid, "backfill-inventory")

    assert %{scan_ref: _scan_ref} =
             insert_endpoint_inventory_rows!(nil, agent_id, "curl-backfill")

    assert table_null_device_count("endpoint_inventory_scans", agent_id) == 1
    assert table_null_device_count("endpoint_inventory_artifacts", agent_id) == 1
    assert table_null_device_count("endpoint_inventory_packages", agent_id) == 1

    assert :ok =
             IdentityReconciler.backfill_endpoint_inventory_device_uid_for_agent(
               agent_id,
               device_uid
             )

    assert table_null_device_count("endpoint_inventory_scans", agent_id) == 0
    assert table_null_device_count("endpoint_inventory_artifacts", agent_id) == 0
    assert table_null_device_count("endpoint_inventory_packages", agent_id) == 0

    assert table_device_count("endpoint_inventory_scans", device_uid) == 1
    assert table_device_count("endpoint_inventory_artifacts", device_uid) == 1
    assert table_device_count("endpoint_inventory_packages", device_uid) == 1
    assert is_integer(EndpointInventoryFleetOrdinal.ordinal_for(device_uid))
  end

  test "populates endpoint inventory device_uid at insert time from device agent_id and bounds null backfills with partial indexes",
       %{actor: actor} do
    device_uid = "sr:" <> Ecto.UUID.generate()
    agent_id = "agent-insert-uid-#{System.unique_integer([:positive])}"

    assert {:ok, _device} =
             create_device(actor, device_uid, "insert-uid-inventory", %{agent_id: agent_id})

    payload = %{
      "agent_id" => agent_id,
      "scan_id" => "scan-insert-uid-#{System.unique_integer([:positive])}",
      "state" => "scanned",
      "coverage_state" => "complete",
      "packages" => [
        %{
          "name" => "openssl",
          "version" => "3.0.13",
          "architecture" => "amd64",
          "package_manager" => "dpkg",
          "ecosystem" => "deb",
          "purl" => "pkg:deb/debian/openssl@3.0.13?arch=amd64"
        }
      ]
    }

    assert {:ok, ingest_result} =
             ServiceRadar.Inventory.EndpointInventoryIngestor.ingest_report(payload,
               actor: actor,
               upload_object: fn _req -> {:error, :not_configured} end
             )

    assert ingest_result.device_uid == device_uid
    assert table_null_device_count("endpoint_inventory_scans", agent_id) == 0
    assert table_null_device_count("endpoint_inventory_packages", agent_id) == 0
    assert table_device_count("endpoint_inventory_scans", device_uid) == 1
    assert table_device_count("endpoint_inventory_packages", device_uid) == 1

    # When no rows have device_uid IS NULL, backfill_endpoint_inventory_device_uid_for_agent
    # must not execute an UPDATE against endpoint_inventory_packages.
    test_pid = self()
    handler_id = "backfill-noop-query-observer-#{System.unique_integer([:positive])}"

    :telemetry.attach(
      handler_id,
      [:serviceradar, :repo, :query],
      fn _event, _measurements, metadata, _config ->
        if is_binary(metadata[:query]) and
             String.contains?(metadata[:query], "UPDATE platform.endpoint_inventory_packages") do
          send(test_pid, {:unexpected_package_update, metadata[:query]})
        end
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler_id) end)

    assert :ok =
             IdentityReconciler.backfill_endpoint_inventory_device_uid_for_agent(
               agent_id,
               device_uid
             )

    refute_receive {:unexpected_package_update, _query}, 50

    # Verify the partial index backs NULL-device_uid backfills on endpoint_inventory_packages.
    plan_text =
      fn ->
        Repo.query!("SET LOCAL enable_seqscan = off")

        %{rows: rows} =
          Repo.query!(
            """
            EXPLAIN (COSTS OFF)
            UPDATE platform.endpoint_inventory_packages
            SET device_uid = $2
            WHERE agent_id = ANY($1)
              AND device_uid IS NULL
            """,
            [[agent_id], device_uid]
          )

        Repo.rollback(Enum.map_join(rows, "\n", &hd(&1)))
      end
      |> Repo.transaction()
      |> elem(1)

    assert plan_text =~ "endpoint_inventory_packages_agent_null_device_uid_idx"
  end

  defp create_device(actor, uid, hostname, extra_attrs \\ %{}) do
    attrs =
      Map.merge(
        %{
          uid: uid,
          hostname: hostname,
          ip: unique_ip_for_uid(uid)
        },
        extra_attrs
      )

    Device
    |> Ash.Changeset.for_create(:create, attrs)
    |> Ash.create(actor: actor)
  end

  defp unique_ip_for_uid(uid) do
    <<a, b, c, _rest::binary>> = :crypto.hash(:sha256, uid)
    "10.#{a}.#{b}.#{max(c, 1)}"
  end

  defp create_interface(actor, device_id, timestamp, interface_uid, if_index, if_name) do
    attrs = %{
      timestamp: timestamp,
      device_id: device_id,
      interface_uid: interface_uid,
      if_index: if_index,
      if_name: if_name
    }

    Interface
    |> Ash.Changeset.for_create(:create, attrs)
    |> Ash.create(actor: actor)
  end

  defp list_interfaces(actor, device_id) do
    Interface
    |> Ash.Query.filter(device_id == ^device_id)
    |> Ash.Query.for_read(:read, %{}, actor: actor)
    |> Ash.read(actor: actor)
  end

  defp insert_endpoint_inventory_rows!(device_uid, agent_id, package_name) do
    now = DateTime.truncate(DateTime.utc_now(), :second)
    scan_id = "scan-#{System.unique_integer([:positive])}"
    package_ref = insert_endpoint_package!(package_name, now)

    {1, [%{id: scan_ref}]} =
      Repo.insert_all(
        "endpoint_inventory_scans",
        [
          %{
            device_uid: device_uid,
            agent_id: agent_id,
            scan_id: scan_id,
            state: "scanned",
            coverage_state: "complete",
            package_count: 1,
            artifact_count: 1,
            current: true,
            last_scan_at: now,
            ingested_at: now,
            inserted_at: now,
            updated_at: now
          }
        ],
        prefix: "platform",
        returning: [:id]
      )

    Repo.insert_all(
      "endpoint_inventory_artifacts",
      [
        %{
          scan_ref: scan_ref,
          agent_id: agent_id,
          device_uid: device_uid,
          object_key: "endpoint-inventory/#{agent_id}/#{scan_id}.json",
          sha256: String.duplicate("a", 64),
          size_bytes: 128,
          artifact_hash: "sha256:" <> String.duplicate("b", 64),
          uploaded_at: now,
          inserted_at: now
        }
      ],
      prefix: "platform"
    )

    Repo.insert_all(
      "endpoint_inventory_packages",
      [
        %{
          scan_ref: scan_ref,
          device_uid: device_uid,
          agent_id: agent_id,
          name: package_name,
          version: "1.0.0",
          architecture: "amd64",
          package_manager: "dpkg",
          ecosystem: "deb",
          purl: "pkg:deb/#{package_name}@1.0.0?arch=amd64",
          purl_canonical: "pkg:deb/#{package_name}@1.0.0?arch=amd64",
          endpoint_package_ref: package_ref,
          current: true,
          inserted_at: now,
          updated_at: now
        }
      ],
      prefix: "platform"
    )

    %{scan_ref: scan_ref, package_ref: package_ref}
  end

  defp insert_endpoint_package!(package_name, now) do
    {_count, [%{id: package_ref}]} =
      Repo.insert_all(
        "endpoint_packages",
        [
          %{
            coordinate_key: "purl:pkg:deb/#{package_name}@1.0.0?arch=amd64",
            purl_canonical: "pkg:deb/#{package_name}@1.0.0?arch=amd64",
            cpes: [],
            package_manager: "dpkg",
            name: package_name,
            version: "1.0.0",
            architecture: "amd64",
            ecosystem: "deb",
            source_scope: "host",
            inserted_at: now,
            updated_at: now
          }
        ],
        prefix: "platform",
        on_conflict: {:replace, [:updated_at]},
        conflict_target: [:coordinate_key],
        returning: [:id]
      )

    package_ref
  end

  defp table_device_count(table, device_uid) do
    %{rows: [[count]]} =
      Repo.query!("SELECT COUNT(*) FROM platform.#{table} WHERE device_uid = $1", [device_uid])

    count
  end

  defp table_null_device_count(table, agent_id) do
    %{rows: [[count]]} =
      Repo.query!(
        "SELECT COUNT(*) FROM platform.#{table} WHERE agent_id = $1 AND device_uid IS NULL",
        [agent_id]
      )

    count
  end

  defp insert_interface_setting!(device_id, interface_uid, attrs) do
    %{rows: [[id]]} =
      Repo.query!(
        """
        INSERT INTO platform.interface_settings
          (device_id, interface_uid, threshold_enabled, threshold_metric,
           threshold_value, threshold_comparison, tags)
        VALUES ($1, $2, $3, $4, $5, $6, $7)
        RETURNING id
        """,
        [
          device_id,
          interface_uid,
          attrs.threshold_enabled,
          attrs.threshold_metric,
          attrs.threshold_value,
          attrs.threshold_comparison,
          attrs.tags
        ]
      )

    id
  end

  defp insert_threshold_state!(interface_settings_id, metric_name, now) do
    Repo.query!(
      """
      INSERT INTO platform.interface_threshold_states
        (interface_settings_id, metric_name, violation_started_at)
      VALUES ($1, $2, $3)
      """,
      [interface_settings_id, metric_name, now]
    )
  end

  defp insert_anomaly_episode!(device_uid, status, now) do
    suffix = System.unique_integer([:positive])
    episode_uid = "ep-merge-#{status}-#{suffix}"
    cleared_at = if status == "open", do: nil, else: now

    Repo.query!(
      """
      INSERT INTO platform.anomaly_episodes
        (episode_uid, finding_uid, device_uid, series_key, detector, status,
         severity_id, peak_severity_id, opened_at, last_seen_at, cleared_at)
      VALUES ($1, $2, $3, $4, 'spike', $5, 2, 2, $6, $6, $7)
      """,
      [
        episode_uid,
        "finding-merge-#{suffix}",
        device_uid,
        "sysmon:cpu:#{device_uid}:#{suffix}",
        status,
        now,
        cleared_at
      ]
    )

    episode_uid
  end

  defp routing_jobs(alert_id) do
    %{rows: rows} =
      Repo.query!(
        """
        SELECT worker, queue, args
        FROM platform.oban_jobs
        WHERE worker = $1 AND args->>'alert_id' = $2
        ORDER BY id
        """,
        ["ServiceRadar.Notifications.RoutingWorker", alert_id]
      )

    Enum.map(rows, fn [worker, queue, args] ->
      %{"worker" => worker, "queue" => queue, "args" => args}
    end)
  end

  defp insert_alert!(device_uid, title) do
    %{rows: [[id]]} =
      Repo.query!(
        """
        INSERT INTO platform.alerts (title, severity, status, device_uid)
        VALUES ($1, 'warning', 'pending', $2)
        RETURNING id
        """,
        [title, device_uid]
      )

    Ecto.UUID.cast!(id)
  end

  defp insert_stateful_alert_rule_state!(rule_id, group_key, group_values, attrs) do
    now = Map.fetch!(attrs, :current_bucket_start)

    %{rows: [[id]]} =
      Repo.query!(
        """
        INSERT INTO platform.stateful_alert_rule_states
          (rule_id, group_key, group_values, window_seconds, bucket_seconds,
           current_bucket_start, bucket_counts, last_seen_at, last_fired_at,
           last_notification_at, cooldown_until, alert_id, first_seen_at, diagnostics)
        VALUES ($1, $2, $3::jsonb, $4, $5, $6, $7::jsonb, $8, $9, $10, $11, $12, $13, $14::jsonb)
        RETURNING id
        """,
        [
          Ecto.UUID.dump!(rule_id),
          group_key,
          group_values,
          Map.get(attrs, :window_seconds, 300),
          Map.get(attrs, :bucket_seconds, 60),
          now,
          Map.get(attrs, :bucket_counts, %{}),
          Map.get(attrs, :last_seen_at),
          Map.get(attrs, :last_fired_at),
          Map.get(attrs, :last_notification_at),
          Map.get(attrs, :cooldown_until),
          case Map.get(attrs, :alert_id) do
            nil -> nil
            uuid -> Ecto.UUID.dump!(uuid)
          end,
          Map.get(attrs, :first_seen_at),
          Map.get(attrs, :diagnostics, %{})
        ]
      )

    Ecto.UUID.cast!(id)
  end

  defp fleet_ordinal_row(device_uid) do
    %{rows: [[ordinal, tombstoned]]} =
      Repo.query!(
        """
        SELECT ordinal, tombstoned
        FROM platform.device_fleet_ordinals
        WHERE uid = $1
        """,
        [device_uid]
      )

    %{ordinal: ordinal, tombstoned: tombstoned}
  end
end
