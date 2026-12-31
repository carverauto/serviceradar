defmodule ServiceRadar.Routing.RoutingDomainTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.EventWriter.Config.Streams
  alias ServiceRadar.EventWriter.Processors.RoutingTelemetry
  alias ServiceRadar.Gnmi.Presets
  alias ServiceRadar.Routing.BgpPrecedence
  alias ServiceRadar.Routing.Queries
  alias ServiceRadar.Routing.SnapshotIngestor
  alias ServiceRadar.Routing.TelemetryPublisher

  defmodule FakeRepo do
    def query(sql, params) do
      if pid = Process.get(:fake_routing_repo_pid) do
        send(pid, {:sql_query, sql, params})
      end

      {:ok, %{num_rows: 1, rows: [], columns: []}}
    end
  end

  describe "BgpPrecedence" do
    test "merges BMP, gNMI, and SNMP with bmp > gnmi > snmp precedence and handles counter resets symmetrically" do
      t1 = ~U[2026-12-31 10:00:00Z]
      t2 = ~U[2026-12-31 10:05:00Z]

      older_bmp = %{
        device_uid: "sr:edge-1",
        vrf: "default",
        peer_ip: "198.51.100.2",
        remote_asn: 64_500,
        state: "established",
        source: "bmp",
        updates_in: 500,
        updates_out: 300,
        observed_at: t1
      }

      newer_bmp_after_reset = %{
        device_uid: "sr:edge-1",
        vrf: "default",
        peer_ip: "198.51.100.2",
        remote_asn: 64_500,
        state: "idle",
        source: "bmp",
        updates_in: 12,
        updates_out: 5,
        observed_at: t2
      }

      snmp = %{
        device_uid: "sr:edge-1",
        vrf: "default",
        peer_ip: "198.51.100.2",
        local_asn: 64_496,
        remote_asn: 64_500,
        state: "established",
        source: "snmp",
        updates_in: 999,
        observed_at: t2
      }

      # In either order, the newer BMP counters win after reset and SNMP fills local_asn.
      [merged_a] = BgpPrecedence.merge_observations([older_bmp, newer_bmp_after_reset, snmp])
      [merged_b] = BgpPrecedence.merge_observations([snmp, newer_bmp_after_reset, older_bmp])

      assert merged_a == merged_b
      assert merged_a.source == "bmp"
      assert merged_a.state == "idle"
      assert merged_a.updates_in == 12
      assert merged_a.updates_out == 5
      assert merged_a.local_asn == 64_496
      assert merged_a.observed_at == t2
    end

    test "SQL upsert passes native JSONB maps and enforces source-and-freshness winner rule" do
      Process.put(:fake_routing_repo_pid, self())
      ts = ~U[2026-12-31 10:00:00Z]

      assert {:ok, 1} =
               BgpPrecedence.upsert_peers(
                 [
                   %{
                     device_uid: "sr:edge-1",
                     vrf: "default",
                     peer_ip: "198.51.100.2",
                     remote_asn: 64_500,
                     state: "established",
                     source: "bmp",
                     address_families: %{"ipv4_unicast" => %{"received" => 42}},
                     metadata: %{"collector" => "bmp-1"},
                     observed_at: ts
                   }
                 ],
                 repo: FakeRepo,
                 now: ts
               )

      assert_receive {:sql_query, sql, params}
      assert sql =~ "EXCLUDED.observed_at >= platform.routing_bgp_peers.observed_at"
      # Native Elixir maps for JSONB (never pre-encoded JSON strings)
      assert Enum.at(params, 10) == %{"ipv4_unicast" => %{"received" => 42}}
      assert Enum.at(params, 20) == %{"collector" => "bmp-1"}
    end

    test "SnapshotIngestor persists BGP/IGP/BFD/L2VPN and publishes JetStream routing telemetry" do
      Process.put(:fake_routing_repo_pid, self())
      parent = self()

      snapshot = %{
        "device_uid" => "sr:edge-1",
        "observed_at" => "2026-12-31T10:00:00Z",
        "bgp_peers" => [
          %{
            "vrf" => "default",
            "peer_ip" => "198.51.100.2",
            "remote_asn" => 64_500,
            "state" => "established",
            "source" => "snmp"
          }
        ],
        "igp_adjacencies" => [
          %{
            "protocol" => "isis",
            "level_or_area" => "L2",
            "interface_name" => "Ethernet1/1",
            "neighbor_id" => "02:00:5e:00:00:02",
            "state" => "down"
          }
        ],
        "bfd_sessions" => [
          %{"vrf" => "default", "remote_ip" => "192.0.2.2", "state" => "down"}
        ],
        "l2vpn_services" => [
          %{
            "service_type" => "vpls",
            "service_name" => "VPLS-1001",
            "oper_state" => "up",
            "pe_count" => 4,
            "mac_fdb_count" => 950,
            "mac_fdb_limit" => 1000,
            "attachment_circuits" => [%{"interface_name" => "pw-1", "peer_ip" => "198.51.100.9"}]
          }
        ]
      }

      assert :ok =
               SnapshotIngestor.ingest_status(%{message: Jason.encode!(snapshot)},
                 repo: FakeRepo,
                 publish: fn subject, body, _opts ->
                   send(parent, {:jetstream_pub, subject, Jason.decode!(body)})
                   :ok
                 end
               )

      assert_receive {:jetstream_pub, "routing.telemetry.bgp", %{"peer_ip" => "198.51.100.2"}}

      assert_receive {:jetstream_pub, "routing.telemetry.igp",
                      %{"protocol" => "isis", "new_state" => "down"}}

      assert_receive {:jetstream_pub, "routing.telemetry.bfd",
                      %{"remote_ip" => "192.0.2.2", "new_state" => "down"}}
    end
  end

  describe "RoutingTelemetry EventWriter stream, flap evaluator, and single-backend persistence" do
    test "uses uppercase ROUTING_TELEMETRY stream name consistently" do
      stream = Streams.routing_telemetry_stream()
      assert stream.name == "ROUTING_TELEMETRY"
      assert stream.stream_name == "ROUTING_TELEMETRY"
      assert stream.subject == "routing.telemetry.>"
    end

    test "persists BGP samples, evaluates BFD flaps, emits OCSF events, and writes strictly to StarRocks when enabled" do
      parent = self()
      now = ~U[2026-12-31 12:00:00Z]

      bgp_msg = %{
        data:
          Jason.encode!(%{
            "event_type" => "bgp_peer_sample",
            "device_uid" => "sr:edge-1",
            "peer_ip" => "198.51.100.2",
            "state" => "established",
            "prefixes_received" => 42,
            "updates_in" => 10,
            "observed_at" => DateTime.to_iso8601(now)
          })
      }

      bfd_msg = %{
        data:
          Jason.encode!(%{
            "event_type" => "bfd_session_transition",
            "device_uid" => "sr:edge-1",
            "remote_ip" => "192.0.2.2",
            "old_state" => "up",
            "new_state" => "down",
            "transitioned" => true,
            "transition_timestamps" => [
              "2026-12-31T11:51:00Z",
              "2026-12-31T11:55:00Z"
            ],
            "observed_at" => DateTime.to_iso8601(now)
          })
      }

      {:ok, result} =
        RoutingTelemetry.process_batch([bgp_msg, bfd_msg],
          backend: :starrocks,
          persist_bfd_state: false,
          now: now,
          load_warehouse: fn dataset, rows ->
            send(parent, {:starrocks_load, dataset, rows})
            {:ok, %{loaded: length(rows)}}
          end,
          insert_cnpg_metrics: fn _rows ->
            flunk("must not write CNPG metrics when StarRocks is active")
          end,
          insert_cnpg_events: fn _rows ->
            flunk("must not write CNPG events when StarRocks is active")
          end
        )

      assert result.backend == :starrocks
      assert result.flap_summary.flaps_1h == 3
      assert result.flap_summary.is_flapping == true
      assert result.metrics_written == 8
      assert result.events_written == 1

      assert_receive {:starrocks_load, :metrics, metric_rows}
      # The default StarRocks primary key budget is 128 bytes across all three columns.
      assert Enum.all?(metric_rows, fn row ->
               8 + byte_size(row.gateway_id) + byte_size(row.series_key) + 2 <= 128
             end)

      assert length(Enum.uniq_by(metric_rows, & &1.series_key)) == length(metric_rows)

      assert Enum.any?(
               metric_rows,
               &(&1.metric_name == "routing.bgp.prefixes_received" and &1.value == 42.0)
             )

      assert Enum.any?(
               metric_rows,
               &(&1.metric_name == "routing.bfd.flaps_1h" and &1.value == 3.0)
             )

      assert_receive {:starrocks_load, :events, [ocsf_event]}
      assert ocsf_event.class_uid == 4001
      assert ocsf_event.unmapped["is_flapping"] == true
    end

    test "writes strictly to CNPG when StarRocks is disabled" do
      parent = self()
      now = ~U[2026-12-31 12:00:00Z]

      {:ok, result} =
        RoutingTelemetry.process_message(
          %{
            "event_type" => "igp_adjacency_transition",
            "protocol" => "isis",
            "device_uid" => "sr:core-1",
            "interface_name" => "Ethernet1/1",
            "neighbor_id" => "192.0.2.2",
            "old_state" => "up",
            "new_state" => "down",
            "observed_at" => now
          },
          backend: :cnpg,
          load_warehouse: fn _, _ -> flunk("must not load StarRocks when CNPG is active") end,
          insert_cnpg_metrics: fn rows ->
            send(parent, {:cnpg_metrics, rows})
            {:ok, length(rows)}
          end,
          insert_cnpg_events: fn rows ->
            send(parent, {:cnpg_events, rows})
            {:ok, length(rows)}
          end
        )

      assert result.backend == :cnpg
      assert_receive {:cnpg_metrics, [%{metric_name: "routing.igp.adjacency_up", value: 0.0}]}
      assert_receive {:cnpg_events, [%{class_uid: 4001, severity_id: 4}]}
    end

    test "gNMI routing_control_plane preset subscribes to every mapped path" do
      preset = Presets.for_preset(:routing_control_plane)
      sub_paths = MapSet.new(preset.subscriptions, & &1["path"])

      for mapping <- preset.metric_mappings do
        assert MapSet.member?(sub_paths, mapping["gnmi_path_pattern"]),
               "missing subscription for mapped path #{mapping["gnmi_path_pattern"]}"
      end
    end

    test "SyncStatusProjector routes gNMI 4001 BGP transition events to SnapshotIngestor" do
      parent = self()
      observed_at = ~U[2026-12-31 12:00:00.000Z]

      payload =
        Jason.encode!(%{
          "class_uid" => 4001,
          "activity_id" => 6,
          "status_id" => 1,
          "time" => DateTime.to_unix(observed_at, :millisecond),
          "message" => "gNMI BGP session-state transition on sr:leaf-gnmi: ESTABLISHED",
          "device" => %{"uid" => "sr:leaf-gnmi"},
          "unmapped" => %{
            "state" => "ESTABLISHED",
            "attributes" => %{
              "network_instance" => "default",
              "neighbor" => "198.51.100.12"
            }
          }
        })

      assert {:ok, :updated} =
               ServiceRadar.Gnmi.SyncStatusProjector.project_payload(payload,
                 ingest_routing: fn event, _opts ->
                   send(parent, {:gnmi_routing_event, event})
                   :ok
                 end
               )

      assert_receive {:gnmi_routing_event, event}
      assert event.event_kind == "bgp_session_state"
      assert event.device_uid == "sr:leaf-gnmi"
      assert event.vrf == "default"
      assert event.peer_ip == "198.51.100.12"
      assert event.state == "ESTABLISHED"
    end

    test "computes L2VPN MAC FDB utilization percentage" do
      assert Queries.mac_fdb_utilization_pct(950, 1000) == 95.0
      assert Queries.mac_fdb_utilization_pct(950, nil) == nil
      assert Queries.mac_fdb_utilization_pct(1200, 1000) == 100.0
    end
  end
end
