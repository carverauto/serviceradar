defmodule ServiceRadar.Routing.RoutingDomainTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.EventWriter.Config.Streams
  alias ServiceRadar.EventWriter.Processors.RoutingTelemetry
  alias ServiceRadar.EventWriter.RoutingTelemetryConsumer
  alias ServiceRadar.Gnmi.Presets
  alias ServiceRadar.Routing.BgpPeer
  alias ServiceRadar.Routing.BgpPrecedence
  alias ServiceRadar.Routing.Queries
  alias ServiceRadar.Routing.SnapshotIngestor
  alias ServiceRadar.Routing.TelemetryPublisher

  defmodule FakeRepo do
    def query(sql, params) do
      if pid = Process.get(:fake_routing_repo_pid) do
        send(pid, {:sql_query, sql, params})
      end

      case Process.get(:fake_routing_query_fn) do
        fun when is_function(fun, 2) -> fun.(sql, params)
        _ -> {:ok, %{num_rows: 1, rows: [], columns: []}}
      end
    end

    def all(query) do
      case Process.get(:fake_routing_all_fn) do
        fun when is_function(fun, 1) -> fun.(query)
        _ -> []
      end
    end
  end

  defmodule FailingHistoryRepo do
    def query(sql, _params) do
      if String.contains?(sql, "SELECT metadata->'transition_timestamps'") do
        {:error, :db_timeout}
      else
        {:ok, %{num_rows: 1, rows: [], columns: []}}
      end
    end
  end

  defmodule MissingRowUpdateRepo do
    def query(sql, _params) do
      if String.contains?(sql, "UPDATE platform.routing_bfd_sessions") do
        {:ok, %{num_rows: 0, rows: [], columns: []}}
      else
        {:ok,
         %{num_rows: 1, rows: [[["2026-12-31T11:55:00Z"]]], columns: ["transition_timestamps"]}}
      end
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
      assert result.metrics_written == 5
      assert result.events_written == 1

      assert_receive {:starrocks_load, :metrics, metric_rows}
      refute Enum.any?(metric_rows, &(&1.metric_name == "routing.bgp.updates_out"))
      refute Enum.any?(metric_rows, &(&1.metric_name == "routing.bgp.prefixes_advertised"))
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

    test "a repeated BFD down sample records state without announcing another transition" do
      sample = %{
        "event_type" => "bfd_session_transition",
        "device_uid" => "sr:edge-1",
        "remote_ip" => "192.0.2.2",
        "old_state" => "down",
        "new_state" => "down",
        "transitioned" => false
      }

      assert {:ok, result} =
               RoutingTelemetry.process_message(sample,
                 backend: :cnpg,
                 persist_bfd_state: false,
                 insert_cnpg_metrics: fn rows -> {:ok, length(rows)} end,
                 insert_cnpg_events: fn _ -> flunk("unchanged state is not a transition") end
               )

      assert result.events == []
      assert result.flap_summary.flaps_1h == 0

      assert Enum.any?(
               result.metrics,
               &(&1.metric_name == "routing.bfd.session_up" and &1.value == 0)
             )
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

    test "propagates BFD history read failures and missing-row updates as batch errors" do
      now = ~U[2026-12-31 12:00:00Z]

      bfd_msg = %{
        data:
          Jason.encode!(%{
            "event_type" => "bfd_session_transition",
            "device_uid" => "sr:edge-1",
            "vrf" => "default",
            "local_ip" => "192.0.2.1",
            "remote_ip" => "192.0.2.2",
            "interface_name" => "Ethernet1/1",
            "old_state" => "up",
            "new_state" => "down",
            "observed_at" => DateTime.to_iso8601(now)
          })
      }

      assert {:error, {:bfd_history_read_failed, :db_timeout}} =
               RoutingTelemetry.process_batch([bfd_msg],
                 backend: :cnpg,
                 repo: FailingHistoryRepo,
                 now: now,
                 insert_cnpg_metrics: fn _ ->
                   flunk("must not write metrics after history read error")
                 end,
                 insert_cnpg_events: fn _ ->
                   flunk("must not write events after history read error")
                 end
               )

      assert {:error, :bfd_session_not_found} =
               RoutingTelemetry.process_batch([bfd_msg],
                 backend: :cnpg,
                 repo: MissingRowUpdateRepo,
                 now: now,
                 insert_cnpg_metrics: fn _ ->
                   flunk("must not write metrics after missing session update")
                 end,
                 insert_cnpg_events: fn _ ->
                   flunk("must not write events after missing session update")
                 end
               )
    end

    test "gNMI routing_control_plane preset defines required BGP, IS-IS, OSPF, and BFD subscriptions and mappings" do
      preset = Presets.for_preset(:routing_control_plane)

      subs_by_path = Map.new(preset.subscriptions, &{&1["path"], &1})
      mappings_by_path = Map.new(preset.metric_mappings, &{&1["gnmi_path_pattern"], &1})

      expected_metrics = [
        {"/network-instances/network-instance/protocols/protocol/bgp/neighbors/neighbor/afi-safis/afi-safi/state/prefixes/received",
         "gnmi.routing.bgp.prefixes_received"},
        {"/network-instances/network-instance/protocols/protocol/bgp/neighbors/neighbor/afi-safis/afi-safi/state/prefixes/sent",
         "gnmi.routing.bgp.prefixes_sent"},
        {"/network-instances/network-instance/protocols/protocol/bgp/neighbors/neighbor/state/messages/received/UPDATE",
         "gnmi.routing.bgp.updates_received"},
        {"/network-instances/network-instance/protocols/protocol/bgp/neighbors/neighbor/state/messages/sent/UPDATE",
         "gnmi.routing.bgp.updates_sent"},
        {"/network-instances/network-instance/protocols/protocol/isis/interfaces/interface/levels/level/adjacencies/adjacency/state/count",
         "gnmi.routing.isis.adjacency_count"},
        {"/network-instances/network-instance/protocols/protocol/ospfv2/areas/area/interfaces/interface/neighbors/neighbor/state/count",
         "gnmi.routing.ospf.neighbor_count"},
        {"/bfd/interfaces/interface/peers/peer/state/session-up", "gnmi.routing.bfd.session_up"}
      ]

      for {path, metric_name} <- expected_metrics do
        assert %{"mode" => "SAMPLE", "sample_interval_ns" => ns} = Map.get(subs_by_path, path)
        assert ns > 0

        assert %{"signal" => "metric", "metric_name" => ^metric_name} =
                 Map.get(mappings_by_path, path)
      end

      expected_events = [
        {"/network-instances/network-instance/protocols/protocol/bgp/neighbors/neighbor/state/session-state",
         "bgp_session_state"},
        {"/network-instances/network-instance/protocols/protocol/isis/interfaces/interface/levels/level/adjacencies/adjacency/state/adjacency-state",
         "isis_adjacency_state"},
        {"/network-instances/network-instance/protocols/protocol/ospfv2/areas/area/interfaces/interface/neighbors/neighbor/state/adjacency-state",
         "ospf_neighbor_state"},
        {"/bfd/interfaces/interface/peers/peer/state/session-state", "bfd_session_state"}
      ]

      for {path, event_kind} <- expected_events do
        assert %{"mode" => "ON_CHANGE", "sample_interval_ns" => 0} = Map.get(subs_by_path, path)

        assert %{"signal" => "ocsf_event", "event_kind" => ^event_kind} =
                 Map.get(mappings_by_path, path)
      end
    end

    test "backfill_from_bmp_sessions deduplicates unified keys deterministically and IGP upsert derives uptime" do
      Process.put(:fake_routing_repo_pid, self())
      now = ~U[2026-12-31 12:00:00Z]

      assert {:ok, 1} = BgpPrecedence.backfill_from_bmp_sessions(repo: FakeRepo, now: now)
      assert_receive {:sql_query, backfill_sql, [^now]}
      assert backfill_sql =~ "SELECT DISTINCT ON"
      assert backfill_sql =~ "s.id DESC"

      assert :ok =
               SnapshotIngestor.ingest_snapshot(
                 %{
                   "device_uid" => "sr:edge-1",
                   "observed_at" => DateTime.to_iso8601(now),
                   "igp_adjacencies" => [
                     %{
                       "protocol" => "ospf",
                       "level_or_area" => "0.0.0.0",
                       "interface_name" => "Ethernet1/1",
                       "neighbor_id" => "192.0.2.2",
                       "state" => "full"
                     }
                   ]
                 },
                 repo: FakeRepo,
                 publish: fn _, _, _ -> :ok end
               )

      assert_receive {:sql_query, _prior_sql, ["sr:edge-1"]}
      assert_receive {:sql_query, igp_sql, igp_params}
      assert igp_sql =~ "EXTRACT(EPOCH FROM"
      assert igp_sql =~ "WHEN EXCLUDED.state NOT IN ('up', 'full')"
      assert Enum.at(igp_params, 8) == nil
      assert Enum.at(igp_params, 11) == now

      # Non-operational IGP state must force uptime_seconds to 0 even if supplied > 0
      assert :ok =
               SnapshotIngestor.ingest_snapshot(
                 %{
                   "device_uid" => "sr:edge-1",
                   "observed_at" => DateTime.to_iso8601(now),
                   "igp_adjacencies" => [
                     %{
                       "protocol" => "isis",
                       "level_or_area" => "L2",
                       "interface_name" => "Ethernet1/1",
                       "neighbor_id" => "02:00:5e:00:00:02",
                       "state" => "down",
                       "uptime_seconds" => 600
                     }
                   ]
                 },
                 repo: FakeRepo,
                 publish: fn _, _, _ -> :ok end
               )

      assert_receive {:sql_query, _prior_sql2, ["sr:edge-1"]}
      assert_receive {:sql_query, _down_sql, down_params}
      assert Enum.at(down_params, 7) == "down"
      assert Enum.at(down_params, 8) == 0
    end

    test "state-only gNMI/BMP updates omit absent counters and list_bgp_peers + sparklines isolate VRFs and surface gNMI metrics" do
      Process.put(:fake_routing_repo_pid, self())
      parent = self()
      now = ~U[2026-12-31 12:00:00Z]

      # State-only gNMI BGP event must not fabricate zero counters on upsert or JetStream publication
      assert :ok =
               SnapshotIngestor.ingest_gnmi_event(
                 %{
                   event_kind: "bgp_session_state",
                   device_uid: "sr:edge-1",
                   vrf: "64500:10",
                   peer_ip: "198.51.100.2",
                   state: "ESTABLISHED",
                   observed_at: now
                 },
                 repo: FakeRepo,
                 publish: fn _subject, body, _opts ->
                   send(parent, {:gnmi_bgp_sample, Jason.decode!(body)})
                   :ok
                 end
               )

      assert_receive {:sql_query, _sql, upsert_params}
      assert Enum.at(upsert_params, 11) == nil
      assert Enum.at(upsert_params, 14) == nil

      assert_receive {:gnmi_bgp_sample, sample}
      assert sample["vrf"] == "64500:10"
      refute Map.has_key?(sample, "prefixes_received")
      refute Map.has_key?(sample, "updates_in")

      # Processing state-only BMP sample emits only routing.bgp.session_up with canonical VRF
      assert BgpPrecedence.bmp_vrf("64500:10") == "64500:10"
      assert BgpPrecedence.bmp_vrf("0:0") == "default"

      {:ok, bmp_res} =
        RoutingTelemetry.process_message(
          %{
            "event_type" => "bgp_peer_sample",
            "device_uid" => "sr:edge-1",
            "vrf" => "64500:10",
            "peer_ip" => "198.51.100.2",
            "state" => "established",
            "source" => "bmp",
            "observed_at" => now
          },
          backend: :cnpg,
          insert_cnpg_metrics: fn rows ->
            send(parent, {:bmp_metric_rows, rows})
            {:ok, length(rows)}
          end,
          insert_cnpg_events: fn _ -> {:ok, 0} end
        )

      assert bmp_res.metrics_written == 1

      assert_receive {:bmp_metric_rows,
                      [%{metric_name: "routing.bgp.session_up", tags: %{"vrf" => "64500:10"}}]}

      # list_bgp_peers enriches state-only peers with latest measured gNMI prefix/update/AFI counters per VRF
      Process.put(:fake_routing_all_fn, fn _query ->
        [
          %BgpPeer{
            id: Ecto.UUID.generate(),
            device_uid: "sr:edge-1",
            vrf: "64500:10",
            peer_ip: "198.51.100.2",
            state: "established",
            admin_status: "enabled",
            source: "gnmi",
            address_families: %{},
            prefixes_received: 0,
            prefixes_accepted: 0,
            prefixes_advertised: 0,
            updates_in: 0,
            updates_out: 0,
            uptime_seconds: 0,
            observed_at: now,
            metadata: %{}
          }
        ]
      end)

      Process.put(:fake_routing_query_fn, fn sql, _params ->
        cond do
          sql =~ "gnmi.routing.bgp.prefixes_received" ->
            {:ok,
             %{
               rows: [
                 [
                   "sr:edge-1",
                   "64500:10",
                   "198.51.100.2",
                   "IPV4_UNICAST",
                   "gnmi.routing.bgp.prefixes_received",
                   420.0
                 ],
                 [
                   "sr:edge-1",
                   "64500:10",
                   "198.51.100.2",
                   "IPV4_UNICAST",
                   "gnmi.routing.bgp.prefixes_sent",
                   120.0
                 ],
                 [
                   "sr:edge-1",
                   "64500:10",
                   "198.51.100.2",
                   "",
                   "gnmi.routing.bgp.updates_received",
                   85.0
                 ],
                 [
                   "sr:edge-1",
                   "64500:10",
                   "198.51.100.2",
                   "",
                   "gnmi.routing.bgp.updates_sent",
                   30.0
                 ]
               ]
             }}

          sql =~ "routing.bgp.updates_in" ->
            {:ok,
             %{
               rows: [
                 ["sr:edge-1", "64500:10", "198.51.100.2", 10.0],
                 ["sr:edge-1", "64500:10", "198.51.100.2", 20.0],
                 ["sr:edge-1", "64500:20", "198.51.100.2", 99.0]
               ]
             }}

          true ->
            {:ok, %{num_rows: 1, rows: [], columns: []}}
        end
      end)

      [peer] = Queries.list_bgp_peers(%{}, repo: FakeRepo, telemetry_backend: :cnpg)
      assert peer.prefixes_received == 420
      assert peer.prefixes_advertised == 120
      assert peer.updates_in == 85
      assert peer.updates_out == 30
      assert peer.address_families == %{"IPV4_UNICAST" => %{"received" => 420, "sent" => 120}}

      sparklines = Queries.bgp_update_sparklines([peer], repo: FakeRepo, telemetry_backend: :cnpg)
      assert Map.get(sparklines, {"sr:edge-1", "64500:10", "198.51.100.2"}) == [10.0, 20.0]
      assert Map.get(sparklines, {"sr:edge-1", "64500:20", "198.51.100.2"}) == [99.0]
    end

    test "RoutingTelemetryConsumer ignores stale pull timeouts and clears active timer on matching timeout" do
      active_id = make_ref()
      stale_id = make_ref()

      state = %RoutingTelemetryConsumer{
        connected: true,
        pull_inflight: 64,
        pull_id: active_id
      }

      assert {:noreply, ^state} =
               RoutingTelemetryConsumer.handle_info({:pull_timeout, stale_id}, state)

      assert {:noreply, next} =
               RoutingTelemetryConsumer.handle_info({:pull_timeout, active_id}, state)

      assert next.pull_inflight == 0
      assert next.pull_id == nil
      assert is_reference(next.timer_ref)
      Process.cancel_timer(next.timer_ref)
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
