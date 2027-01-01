defmodule ServiceRadar.Routing.RoutingDomainTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.Edge.Projectors.MapperRoutingSnapshot
  alias Serviceradar.Edge.V1.AddonRecordV1
  alias Serviceradar.Edge.V1.EdgeRecordV1
  alias ServiceRadar.EventWriter.Config.Streams
  alias ServiceRadar.EventWriter.Processors.RoutingTelemetry
  alias ServiceRadar.EventWriter.RoutingTelemetryConsumer
  alias ServiceRadar.Gnmi.Presets
  alias ServiceRadar.Gnmi.SyncStatusProjector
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
               SnapshotIngestor.ingest_payload(Jason.encode!(snapshot),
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

    test "IGP upsert derives uptime and forces non-operational state uptime to zero" do
      Process.put(:fake_routing_repo_pid, self())
      now = ~U[2026-12-31 12:00:00Z]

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

      assert igp_sql =~
               "WHERE EXCLUDED.observed_at >= platform.routing_igp_adjacencies.observed_at"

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

    test "stale IGP and BFD observations do not mutate rows or publish transitions, and publish failures propagate" do
      parent = self()
      newer = ~U[2026-12-31 12:10:00Z]
      older = ~U[2026-12-31 12:00:00Z]

      Process.put(:fake_routing_query_fn, fn sql, _params ->
        cond do
          sql =~ "FROM platform.routing_igp_adjacencies" ->
            {:ok, %{rows: [["isis", "L2", "Ethernet1/1", "02:00:5e:00:00:02", "up", newer]]}}

          sql =~ "FROM platform.routing_bfd_sessions" ->
            {:ok,
             %{rows: [["default", "192.0.2.1", "192.0.2.2", "Ethernet1/1", 42, "up", newer]]}}

          true ->
            {:ok, %{num_rows: 1, rows: [], columns: []}}
        end
      end)

      assert :ok =
               SnapshotIngestor.ingest_snapshot(
                 %{
                   "device_uid" => "sr:edge-1",
                   "observed_at" => DateTime.to_iso8601(older),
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
                     %{
                       "vrf" => "default",
                       "local_ip" => "192.0.2.1",
                       "remote_ip" => "192.0.2.2",
                       "interface_name" => "Ethernet1/1",
                       "state" => "down"
                     }
                   ]
                 },
                 repo: FakeRepo,
                 publish: fn subject, body, _opts ->
                   send(parent, {:unexpected_pub, subject, body})
                   :ok
                 end
               )

      refute_receive {:unexpected_pub, _, _}

      # Publish failure must propagate as an error rather than returning :ok
      fresher = ~U[2026-12-31 12:15:00Z]

      assert {:error, :nats_unavailable} =
               SnapshotIngestor.ingest_snapshot(
                 %{
                   "device_uid" => "sr:edge-1",
                   "observed_at" => DateTime.to_iso8601(fresher),
                   "igp_adjacencies" => [
                     %{
                       "protocol" => "isis",
                       "level_or_area" => "L2",
                       "interface_name" => "Ethernet1/1",
                       "neighbor_id" => "02:00:5e:00:00:02",
                       "state" => "down"
                     }
                   ]
                 },
                 repo: FakeRepo,
                 publish: fn _subject, _body, _opts -> {:error, :nats_unavailable} end
               )

      # Durable fallback enqueues when direct JetStream publish fails
      assert :ok =
               TelemetryPublisher.publish_igp_transition(
                 %{
                   "device_uid" => "sr:edge-1",
                   "protocol" => "isis",
                   "neighbor_id" => "02:00:5e:00:00:02",
                   "old_state" => "up",
                   "new_state" => "down",
                   "observed_at" => DateTime.to_iso8601(fresher)
                 },
                 in_transaction?: fn -> false end,
                 publish: fn _subject, _body, _opts -> {:error, :timeout} end,
                 enqueue: fn job ->
                   send(parent, {:enqueued_durable_job, job})
                   {:ok, job}
                 end
               )

      assert_receive {:enqueued_durable_job, _job}
    after
      Process.delete(:fake_routing_query_fn)
    end

    test "bfd_health_summary reads period-specific historical telemetry instead of copying current totals" do
      Process.put(:fake_routing_query_fn, fn sql, _params ->
        cond do
          sql =~ "FROM platform.routing_bfd_sessions" ->
            {:ok, %{rows: [["EOS", 1, 1, 0, 0, 0, 1]]}}

          sql =~ "FROM platform.timeseries_metrics" ->
            # Down for 6 days (600 down samples), restored today (10 up in 1h, 100 up in 24h)
            {:ok, %{rows: [[10, 0, 0, 100, 0, 1, 100, 600, 4]]}}

          true ->
            {:ok, %{rows: []}}
        end
      end)

      summary = Queries.bfd_health_summary(repo: FakeRepo, telemetry_backend: :cnpg)

      assert summary.totals.up == 1
      assert summary.totals.down == 0

      assert summary.periods == [
               %{period: "1h", up: 10, down: 0, flaps: 0},
               %{period: "24h", up: 100, down: 0, flaps: 1},
               %{period: "7d", up: 100, down: 600, flaps: 4}
             ]
    after
      Process.delete(:fake_routing_query_fn)
    end

    test "SyncStatusProjector preserves OSPF router_id and BFD discriminators without assigning discriminator to remote_ip" do
      observed_at = ~U[2026-12-31 12:00:00.000Z]

      ospf_event = %{
        "class_uid" => 4001,
        "time" => DateTime.to_unix(observed_at, :millisecond),
        "message" => "gNMI OSPF neighbor-state transition on sr:core-1: FULL",
        "device" => %{"uid" => "sr:core-1"},
        "unmapped" => %{
          "state" => "FULL",
          "attributes" => %{
            "network_instance" => "default",
            "area" => "0.0.0.1",
            "interface" => "Ethernet1/2",
            "router_id" => "198.51.100.2"
          }
        }
      }

      assert {:ok, parsed_ospf} = SyncStatusProjector.parse_routing_event(ospf_event)
      assert parsed_ospf.event_kind == "ospf_neighbor_state"
      assert parsed_ospf.neighbor_id == "198.51.100.2"
      assert parsed_ospf.level_or_area == "0.0.0.1"
      assert parsed_ospf.interface_name == "Ethernet1/2"

      bfd_event = %{
        "class_uid" => 4001,
        "time" => DateTime.to_unix(observed_at, :millisecond),
        "message" => "gNMI BFD session-state transition on sr:core-1: DOWN",
        "device" => %{"uid" => "sr:core-1"},
        "unmapped" => %{
          "state" => "DOWN",
          "attributes" => %{
            "interface" => "Ethernet1/1",
            "local_discriminator" => "42"
          }
        }
      }

      assert {:ok, parsed_bfd} = SyncStatusProjector.parse_routing_event(bfd_event)
      assert parsed_bfd.event_kind == "bfd_session_state"
      assert parsed_bfd.local_disc == 42
      assert is_nil(parsed_bfd.remote_ip)

      # Without a known session for discriminator 42, SnapshotIngestor must NOT project remote_ip="42"
      parent = self()

      Process.put(:fake_routing_query_fn, fn sql, params ->
        if sql =~ "INSERT INTO platform.routing_bfd_sessions" do
          send(parent, {:bfd_insert, params})
        end

        {:ok, %{num_rows: 1, rows: [], columns: []}}
      end)

      assert :ok =
               SnapshotIngestor.ingest_gnmi_event(parsed_bfd,
                 repo: FakeRepo,
                 publish: fn _, _, _ -> :ok end
               )

      refute_receive {:bfd_insert, _}

      # When an existing session has local_disc=42, gNMI resolves its real remote_ip
      Process.put(:fake_routing_query_fn, fn sql, params ->
        cond do
          sql =~ "FROM platform.routing_bfd_sessions" ->
            {:ok,
             %{
               rows: [
                 [
                   "default",
                   "192.0.2.1",
                   "192.0.2.2",
                   "Ethernet1/1",
                   42,
                   "up",
                   ~U[2026-12-31 11:55:00Z]
                 ]
               ]
             }}

          sql =~ "INSERT INTO platform.routing_bfd_sessions" ->
            send(parent, {:bfd_insert, params})
            {:ok, %{num_rows: 1, rows: [], columns: []}}

          true ->
            {:ok, %{num_rows: 1, rows: [], columns: []}}
        end
      end)

      assert :ok =
               SnapshotIngestor.ingest_gnmi_event(parsed_bfd,
                 repo: FakeRepo,
                 publish: fn _, _, _ -> :ok end
               )

      assert_receive {:bfd_insert, bfd_params}
      assert Enum.at(bfd_params, 3) == "192.0.2.2"
      assert Enum.at(bfd_params, 5) == 42
    after
      Process.delete(:fake_routing_query_fn)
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
               SyncStatusProjector.project_payload(payload,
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

    test "IGP metric identity distinguishes L1 and L2 adjacencies on the same neighbor and interface in CNPG and StarRocks" do
      observed_at = ~U[2026-12-31 12:00:00Z]

      l1 = %{
        "event_type" => "igp_adjacency_transition",
        "device_uid" => "sr:core-1",
        "protocol" => "isis",
        "level_or_area" => "L1",
        "interface_name" => "Ethernet1/1",
        "neighbor_id" => "02:00:5e:00:00:02",
        "old_state" => "up",
        "new_state" => "down",
        "observed_at" => DateTime.to_iso8601(observed_at)
      }

      l2 = Map.put(l1, "level_or_area", "L2")

      assert {:ok, cnpg_res} =
               RoutingTelemetry.process_batch(
                 [%{data: Jason.encode!(l1)}, %{data: Jason.encode!(l2)}],
                 backend: :cnpg,
                 repo: FakeRepo,
                 insert_cnpg_metrics: fn rows -> {:ok, length(rows)} end,
                 insert_cnpg_events: fn rows -> {:ok, length(rows)} end
               )

      [m1, m2] = cnpg_res.metrics
      assert m1.tags["level_or_area"] == "L1"
      assert m2.tags["level_or_area"] == "L2"
      assert m1.series_key != m2.series_key

      parent = self()

      assert {:ok, _sr_res} =
               RoutingTelemetry.process_batch(
                 [%{data: Jason.encode!(l1)}, %{data: Jason.encode!(l2)}],
                 backend: :starrocks,
                 repo: FakeRepo,
                 load_warehouse: fn
                   :metrics, rows ->
                     send(parent, {:sr_metrics, rows})
                     {:ok, %{loaded: length(rows)}}

                   :events, rows ->
                     {:ok, %{loaded: length(rows)}}
                 end
               )

      assert_receive {:sr_metrics, [sr1, sr2]}
      assert sr1.series_key != sr2.series_key
    end

    test "BFD 24-hour flap counting does not truncate active-window transitions at 256" do
      now = ~U[2026-12-31 12:00:00Z]

      prior =
        for i <- 1..287 do
          DateTime.shift(now, minute: -i * 5)
        end

      payload = %{
        "event_type" => "bfd_session_transition",
        "device_uid" => "sr:edge-1",
        "vrf" => "default",
        "local_ip" => "192.0.2.1",
        "remote_ip" => "192.0.2.2",
        "interface_name" => "Ethernet1/1",
        "old_state" => "up",
        "new_state" => "down",
        "transitioned" => true,
        "observed_at" => DateTime.to_iso8601(now),
        "transition_timestamps" => Enum.map(prior, &DateTime.to_iso8601/1)
      }

      parent = self()

      Process.put(:fake_routing_query_fn, fn sql, params ->
        if sql =~ "UPDATE platform.routing_bfd_sessions" do
          send(parent, {:bfd_update, params})
        end

        {:ok, %{num_rows: 1, rows: [], columns: []}}
      end)

      assert {:ok, res} =
               RoutingTelemetry.process_message(payload,
                 backend: :cnpg,
                 repo: FakeRepo,
                 insert_cnpg_metrics: fn rows -> {:ok, length(rows)} end,
                 insert_cnpg_events: fn rows -> {:ok, length(rows)} end
               )

      assert res.flap_summary.flaps_24h == 288
      assert res.flap_summary.flaps_1h == 13
      assert res.flap_summary.is_flapping

      assert_receive {:bfd_update, params}
      assert Enum.at(params, 6) == 288
      assert length(Enum.at(params, 8)) == 288
    after
      Process.delete(:fake_routing_query_fn)
    end

    test "bfd_health_summary scopes by device/flapping filters and bfd_session_timelines keys per session across CNPG and StarRocks" do
      parent = self()

      Process.put(:fake_routing_query_fn, fn sql, params ->
        send(parent, {:bfd_sql, sql, params})

        cond do
          sql =~ "FROM platform.routing_bfd_sessions s" and
              sql =~ "LEFT JOIN platform.ocsf_devices" ->
            {:ok, %{rows: [["EOS", 1, 0, 1, 1, 5, 14]]}}

          sql =~ "GROUP BY 1, 2, 3, 4" ->
            {:ok,
             %{
               rows: [
                 [
                   "sr:edge-1",
                   "default",
                   "192.0.2.2",
                   "Ethernet1/1",
                   2,
                   4,
                   5,
                   10,
                   20,
                   14,
                   100,
                   40,
                   22
                 ],
                 [
                   "sr:edge-2",
                   "default",
                   "192.0.2.9",
                   "Ethernet1/2",
                   60,
                   0,
                   0,
                   1440,
                   0,
                   0,
                   10_000,
                   0,
                   0
                 ]
               ]
             }}

          sql =~ "FROM platform.timeseries_metrics m" ->
            {:ok, %{rows: [[2, 4, 5, 10, 20, 14, 100, 40, 22]]}}

          true ->
            {:ok, %{rows: []}}
        end
      end)

      summary =
        Queries.bfd_health_summary(
          %{"device_uid" => "sr:edge-1", "flapping" => "true"},
          repo: FakeRepo,
          telemetry_backend: :cnpg
        )

      assert summary.totals.flapping == 1

      assert Enum.find(summary.periods, &(&1.period == "1h")) == %{
               period: "1h",
               up: 2,
               down: 4,
               flaps: 5
             }

      assert_receive {:bfd_sql, os_sql, ["sr:edge-1", true]}
      assert os_sql =~ "s.device_uid = $1"
      assert os_sql =~ "s.is_flapping = $2"
      assert_receive {:bfd_sql, period_sql, ["sr:edge-1", true]}
      assert period_sql =~ "EXISTS"

      sessions = [
        %{
          device_uid: "sr:edge-1",
          vrf: "default",
          remote_ip: "192.0.2.2",
          interface_name: "Ethernet1/1"
        }
      ]

      cnpg_timelines =
        Queries.bfd_session_timelines(sessions, repo: FakeRepo, telemetry_backend: :cnpg)

      key = {"sr:edge-1", "default", "192.0.2.2", "Ethernet1/1"}

      assert Map.fetch!(cnpg_timelines, key) == [
               %{period: "1h", up: 2, down: 4, flaps: 5},
               %{period: "24h", up: 10, down: 20, flaps: 14},
               %{period: "7d", up: 100, down: 40, flaps: 22}
             ]

      sr_timelines =
        Queries.bfd_session_timelines(sessions,
          telemetry_backend: :starrocks,
          warehouse_query: fn sql ->
            assert sql =~ "GROUP BY 1, 2, 3, 4"
            assert sql =~ "'sr:edge-1'"

            {:ok,
             %{
               rows: [
                 [
                   "sr:edge-1",
                   "default",
                   "192.0.2.2",
                   "Ethernet1/1",
                   3,
                   1,
                   2,
                   12,
                   8,
                   6,
                   80,
                   12,
                   9
                 ]
               ]
             }}
          end
        )

      assert Map.fetch!(sr_timelines, key) == [
               %{period: "1h", up: 3, down: 1, flaps: 2},
               %{period: "24h", up: 12, down: 8, flaps: 6},
               %{period: "7d", up: 80, down: 12, flaps: 9}
             ]
    after
      Process.delete(:fake_routing_query_fn)
    end

    test "MapperRoutingSnapshot edge projector validates standing-grant AddonRecordV1 envelopes" do
      payload =
        Jason.encode!(%{
          "device_uid" => "sr:edge-1",
          "bgp_peers" => []
        })

      env = %AddonRecordV1{
        addon_id: "mapper_routing_snapshot",
        addon_version: "1",
        instance: "sr:edge-1",
        seq: 1,
        payload: payload
      }

      body = AddonRecordV1.encode(env)

      record = %EdgeRecordV1{
        source_authorization: nil,
        payload_family: :EDGE_RECORD_PAYLOAD_FAMILY_RECORD_BATCH_V1,
        compression: :EDGE_RECORD_COMPRESSION_NONE,
        encoded_size: byte_size(body),
        uncompressed_size: byte_size(body),
        payload_sha256: :crypto.hash(:sha256, body),
        projected_row_count: 1,
        payload: body
      }

      assert {:ok, %AddonRecordV1{instance: "sr:edge-1", seq: 1}} =
               MapperRoutingSnapshot.decode(record)

      assert {:error, :mapper_routing_snapshot_row_count} =
               MapperRoutingSnapshot.decode(%{record | projected_row_count: 2})
    end
  end
end
