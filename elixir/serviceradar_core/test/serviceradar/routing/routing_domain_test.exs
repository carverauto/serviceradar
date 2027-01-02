defmodule ServiceRadar.Routing.RoutingDomainTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.Edge.Projectors.MapperRoutingSnapshot
  alias Serviceradar.Edge.V1.AddonRecordV1
  alias Serviceradar.Edge.V1.EdgeRecordV1
  alias ServiceRadar.Gnmi.Presets
  alias ServiceRadar.Gnmi.SyncStatusProjector
  alias Serviceradar.Metric.V1.MetricBatch
  alias ServiceRadar.Routing.BfdFlapTracker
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

    test "SnapshotIngestor persists BGP/IGP/BFD/L2VPN, emits table completeness telemetry, and publishes JetStream routing telemetry" do
      Process.put(:fake_routing_repo_pid, self())
      parent = self()
      handler_id = "routing-snapshot-test-#{System.unique_integer([:positive])}"

      :ok =
        :telemetry.attach(
          handler_id,
          [:serviceradar, :routing, :snapshot_ingested],
          fn _event, measurements, metadata, _config ->
            send(parent, {:snapshot_telemetry, measurements, metadata})
          end,
          nil
        )

      on_exit(fn -> :telemetry.detach(handler_id) end)

      snapshot = %{
        "device_uid" => "sr:edge-1",
        "observed_at" => "2026-12-31T10:00:00Z",
        "complete" => false,
        "completed_tables" => ["igp_adjacencies", "l2vpn_services"],
        "truncated" => %{"bgp_peers" => true},
        "failed_tables" => %{"bfd_sessions" => true},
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
          %{
            "vrf" => "default",
            "local_ip" => "192.0.2.1",
            "remote_ip" => "192.0.2.2",
            "interface_name" => "Ethernet1/1",
            "state" => "down"
          }
        ],
        "l2vpn_services" => [
          %{
            "service_type" => "vpls",
            "service_name" => "VPLS-1001",
            "oper_state" => "up",
            "pe_count" => 4,
            "attachment_circuits" => [%{"interface_name" => "pw-1", "peer_ip" => "198.51.100.9"}]
          }
        ]
      }

      assert :ok =
               SnapshotIngestor.ingest_payload(Jason.encode!(snapshot),
                 repo: FakeRepo,
                 persist_bfd_state: false,
                 publish: fn subject, body, _opts ->
                   decoded =
                     if String.starts_with?(subject, "metrics.") do
                       MetricBatch.decode(body)
                     else
                       Jason.decode!(body)
                     end

                   send(parent, {:jetstream_pub, subject, decoded})
                   :ok
                 end
               )

      assert_receive {:snapshot_telemetry, %{bgp_peers: 1, bfd_sessions: 1}, meta}
      assert meta.device_uid == "sr:edge-1"
      assert meta.complete == false
      assert meta.truncated == [:bgp_peers]
      assert meta.failed_tables == [:bfd_sessions]
      assert meta.completed_tables == [:igp_adjacencies, :l2vpn_services]

      assert_receive {:jetstream_pub, "metrics.routing.bgp", %MetricBatch{} = bgp_batch}
      assert bgp_batch.resource.device_id == "sr:edge-1"
      assert bgp_batch.resource.target_device_ip == "198.51.100.2"

      assert_receive {:jetstream_pub, "metrics.routing.igp", %MetricBatch{} = igp_batch}
      assert [%{name: "routing.igp.adjacency_up", points: [%{value: +0.0}]}] = igp_batch.metrics

      assert_receive {:jetstream_pub, "events.ocsf.routing.v1",
                      %{
                        "class_uid" => 4001,
                        "unmapped" => %{"protocol" => "isis", "new_state" => "down"}
                      }}

      assert_receive {:jetstream_pub, "metrics.routing.bfd", %MetricBatch{} = bfd_batch}
      assert Enum.any?(bfd_batch.metrics, &(&1.name == "routing.bfd.session_up"))
    end

    test "SnapshotIngestor resolves mapper mac- device_uid to canonical sr: UID across DB writes, telemetry, and JetStream" do
      Process.put(:fake_routing_repo_pid, self())
      parent = self()
      canonical = "sr:00000000-0000-4000-8000-0000000000b1"
      handler_id = "routing-canonical-uid-test-#{System.unique_integer([:positive])}"

      :ok =
        :telemetry.attach(
          handler_id,
          [:serviceradar, :routing, :snapshot_ingested],
          fn _event, _measurements, metadata, _config ->
            send(parent, {:snapshot_meta, metadata})
          end,
          nil
        )

      on_exit(fn -> :telemetry.detach(handler_id) end)

      Process.put(:fake_routing_query_fn, fn sql, params ->
        if sql =~ "FROM platform.device_identifiers" and params == ["02AABBCCDDEE"] do
          {:ok, %{num_rows: 1, rows: [[canonical]], columns: ["uid"]}}
        else
          {:ok, %{num_rows: 1, rows: [], columns: []}}
        end
      end)

      snapshot = %{
        "device_uid" => "mac-02aabbccddee",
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
            "protocol" => "ospf",
            "level_or_area" => "0.0.0.0",
            "interface_name" => "Ethernet1/1",
            "neighbor_id" => "192.0.2.2",
            "state" => "full"
          }
        ],
        "bfd_sessions" => [
          %{
            "vrf" => "default",
            "local_ip" => "192.0.2.1",
            "remote_ip" => "192.0.2.2",
            "interface_name" => "Ethernet1/1",
            "state" => "up"
          }
        ],
        "l2vpn_services" => [
          %{
            "service_type" => "vpls",
            "service_name" => "VPLS-1001",
            "oper_state" => "up"
          }
        ]
      }

      assert :ok =
               SnapshotIngestor.ingest_payload(Jason.encode!(snapshot),
                 repo: FakeRepo,
                 persist_bfd_state: false,
                 publish: fn subject, body, _opts ->
                   if String.starts_with?(subject, "metrics.") do
                     send(parent, {:jetstream_metric, subject, MetricBatch.decode(body)})
                   end

                   :ok
                 end
               )

      assert_receive {:snapshot_meta, %{device_uid: ^canonical}}

      assert_receive {:sql_query, lookup_sql, ["02AABBCCDDEE"]}
      assert lookup_sql =~ "FROM platform.device_identifiers"

      assert_receive {:sql_query, bgp_sql, [^canonical | _]}
      assert bgp_sql =~ "INSERT INTO platform.routing_bgp_peers"

      assert_receive {:sql_query, igp_prior_sql, [^canonical]}
      assert igp_prior_sql =~ "FROM platform.routing_igp_adjacencies"

      assert_receive {:sql_query, igp_sql, [^canonical | _]}
      assert igp_sql =~ "INSERT INTO platform.routing_igp_adjacencies"

      assert_receive {:sql_query, bfd_prior_sql, [^canonical]}
      assert bfd_prior_sql =~ "FROM platform.routing_bfd_sessions"

      assert_receive {:sql_query, bfd_sql, [^canonical | _]}
      assert bfd_sql =~ "INSERT INTO platform.routing_bfd_sessions"

      assert_receive {:sql_query, l2vpn_sql, [^canonical | _]}
      assert l2vpn_sql =~ "INSERT INTO platform.routing_l2vpn_services"

      assert_receive {:jetstream_metric, "metrics.routing.bgp",
                      %MetricBatch{resource: %{device_id: ^canonical}}}

      assert_receive {:jetstream_metric, "metrics.routing.igp",
                      %MetricBatch{resource: %{device_id: ^canonical}}}

      assert_receive {:jetstream_metric, "metrics.routing.bfd",
                      %MetricBatch{resource: %{device_id: ^canonical}}}
    after
      Process.delete(:fake_routing_query_fn)
    end
  end

  describe "TelemetryPublisher (telemetry-writer MetricBatch + OCSF) and BfdFlapTracker" do
    test "uses canonical telemetry-writer subjects for metrics and OCSF events" do
      assert TelemetryPublisher.subject("bgp") == "metrics.routing.bgp"
      assert TelemetryPublisher.subject("igp") == "metrics.routing.igp"
      assert TelemetryPublisher.subject("bfd") == "metrics.routing.bfd"
      assert TelemetryPublisher.event_subject() == "events.ocsf.routing.v1"
    end

    test "publishes BGP MetricBatch protobufs and omits absent counters" do
      parent = self()
      now = ~U[2026-12-31 12:00:00Z]

      sample = %{
        "device_uid" => "sr:edge-1",
        "peer_ip" => "198.51.100.2",
        "state" => "established",
        "prefixes_received" => 42,
        "updates_in" => 10,
        "observed_at" => DateTime.to_iso8601(now)
      }

      assert :ok =
               TelemetryPublisher.publish_bgp_sample(sample,
                 publish: fn subject, body, _opts ->
                   send(parent, {:pub, subject, MetricBatch.decode(body)})
                   :ok
                 end
               )

      assert_receive {:pub, "metrics.routing.bgp", %MetricBatch{} = batch}
      assert batch.schema_version == "serviceradar.metric.v1"
      assert batch.resource.device_id == "sr:edge-1"
      assert batch.resource.target_device_ip == "198.51.100.2"
      assert batch.ingest_identity.source == "routing-telemetry"

      names = Enum.map(batch.metrics, & &1.name)
      assert "routing.bgp.prefixes_received" in names
      assert "routing.bgp.updates_in" in names
      assert "routing.bgp.session_up" in names
      refute "routing.bgp.updates_out" in names
      refute "routing.bgp.prefixes_advertised" in names

      rx = Enum.find(batch.metrics, &(&1.name == "routing.bgp.prefixes_received"))
      assert hd(rx.points).value == 42.0
      assert rx.kind == :METRIC_KIND_GAUGE

      upd = Enum.find(batch.metrics, &(&1.name == "routing.bgp.updates_in"))
      assert hd(upd.points).value == 10.0
      assert upd.kind == :METRIC_KIND_SUM
      assert upd.temporality == :METRIC_TEMPORALITY_CUMULATIVE
      assert upd.is_monotonic == true
      assert upd.counter_width == 64
    end

    test "build_ocsf_routing_event emits deterministic timestamp-ordered RFC 9562 UUIDv7 ids" do
      t1 = ~U[2026-12-31 12:00:00.000Z]
      t2 = ~U[2026-12-31 12:00:05.000Z]

      attrs = %{
        "device_uid" => "sr:edge-1",
        "vrf" => "default",
        "protocol" => "bfd",
        "interface_name" => "Ethernet1/1",
        "local_ip" => "192.0.2.1",
        "remote_ip" => "192.0.2.2",
        "old_state" => "up",
        "new_state" => "down",
        "observed_at" => t1
      }

      ev1a = TelemetryPublisher.build_ocsf_routing_event(attrs)
      ev1b = TelemetryPublisher.build_ocsf_routing_event(attrs)
      ev2 = TelemetryPublisher.build_ocsf_routing_event(Map.put(attrs, "observed_at", t2))

      uuid_v7_re = ~r/^[0-9a-f]{8}-[0-9a-f]{4}-7[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/
      assert ev1a["id"] == ev1b["id"]
      assert ev1a["id"] =~ uuid_v7_re
      assert ev2["id"] =~ uuid_v7_re
      assert ev1a["id"] < ev2["id"]
    end

    test "BfdFlapTracker evaluates flapping windows and TelemetryPublisher emits OCSF events only on transitions" do
      parent = self()
      now = ~U[2026-12-31 12:00:00Z]

      {:ok, summary} =
        BfdFlapTracker.record_transition(
          %{
            "device_uid" => "sr:edge-1",
            "remote_ip" => "192.0.2.2",
            "old_state" => "up",
            "new_state" => "down",
            "transitioned" => true,
            "transition_timestamps" => ["2026-12-31T11:51:00Z", "2026-12-31T11:55:00Z"],
            "observed_at" => DateTime.to_iso8601(now)
          },
          persist_bfd_state: false,
          now: now
        )

      assert summary == %{flaps_1h: 3, flaps_24h: 3, is_flapping: true}

      assert :ok =
               TelemetryPublisher.publish_bfd_transition(
                 %{
                   "device_uid" => "sr:edge-1",
                   "local_ip" => "192.0.2.1",
                   "remote_ip" => "192.0.2.2",
                   "interface_name" => "Ethernet1/1",
                   "old_state" => "up",
                   "new_state" => "down",
                   "transitioned" => true,
                   "flaps_1h" => summary.flaps_1h,
                   "is_flapping" => summary.is_flapping,
                   "observed_at" => DateTime.to_iso8601(now)
                 },
                 publish: fn subject, body, _opts ->
                   decoded =
                     if String.starts_with?(subject, "metrics."),
                       do: MetricBatch.decode(body),
                       else: Jason.decode!(body)

                   send(parent, {:pub, subject, decoded})
                   :ok
                 end
               )

      assert_receive {:pub, "metrics.routing.bfd", %MetricBatch{} = bfd_batch}
      flaps = Enum.find(bfd_batch.metrics, &(&1.name == "routing.bfd.flaps_1h"))
      assert hd(flaps.points).value == 3.0
      assert Enum.any?(flaps.tags, &(&1.key == "local_ip"))

      assert_receive {:pub, "events.ocsf.routing.v1", ocsf_event}
      assert ocsf_event["class_uid"] == 4001
      assert ocsf_event["severity_id"] == 4
      assert ocsf_event["unmapped"]["is_flapping"] == true

      # Repeated down sample records metric without emitting another OCSF transition event
      assert :ok =
               TelemetryPublisher.publish_bfd_transition(
                 %{
                   "device_uid" => "sr:edge-1",
                   "local_ip" => "192.0.2.1",
                   "remote_ip" => "192.0.2.2",
                   "interface_name" => "Ethernet1/1",
                   "old_state" => "down",
                   "new_state" => "down",
                   "transitioned" => false,
                   "observed_at" => DateTime.to_iso8601(now)
                 },
                 publish: fn subject, _body, _opts ->
                   send(parent, {:repeat_pub, subject})
                   :ok
                 end
               )

      assert_receive {:repeat_pub, "metrics.routing.bfd"}
      refute_receive {:repeat_pub, "events.ocsf.routing.v1"}

      # Incomplete BFD identity (missing local_ip) must be rejected without publishing
      assert {:error, :incomplete_bfd_identity} =
               TelemetryPublisher.publish_bfd_transition(
                 %{
                   "device_uid" => "sr:edge-1",
                   "remote_ip" => "192.0.2.2",
                   "old_state" => "up",
                   "new_state" => "down",
                   "observed_at" => DateTime.to_iso8601(now)
                 },
                 publish: fn subject, _body, _opts ->
                   send(parent, {:unexpected_incomplete_pub, subject})
                   :ok
                 end
               )

      refute_receive {:unexpected_incomplete_pub, _}
    end

    test "publishes IGP adjacency metric and OCSF event on down transition" do
      parent = self()
      now = ~U[2026-12-31 12:00:00Z]

      assert :ok =
               TelemetryPublisher.publish_igp_transition(
                 %{
                   "protocol" => "isis",
                   "device_uid" => "sr:core-1",
                   "interface_name" => "Ethernet1/1",
                   "neighbor_id" => "192.0.2.2",
                   "old_state" => "up",
                   "new_state" => "down",
                   "observed_at" => now
                 },
                 publish: fn subject, body, _opts ->
                   decoded =
                     if String.starts_with?(subject, "metrics."),
                       do: MetricBatch.decode(body),
                       else: Jason.decode!(body)

                   send(parent, {:igp_pub, subject, decoded})
                   :ok
                 end
               )

      assert_receive {:igp_pub, "metrics.routing.igp",
                      %MetricBatch{
                        metrics: [%{name: "routing.igp.adjacency_up", points: [%{value: +0.0}]}]
                      }}

      assert_receive {:igp_pub, "events.ocsf.routing.v1",
                      %{
                        "class_uid" => 4001,
                        "severity_id" => 4,
                        "log_name" => "events.ocsf.routing.v1"
                      }}

      for {proto, old_s, new_s} <- [
            {"ospf", "full", "exchangeStart"},
            {"isis", "up", "initializing"}
          ] do
        assert :ok =
                 TelemetryPublisher.publish_igp_transition(
                   %{
                     "protocol" => proto,
                     "device_uid" => "sr:core-1",
                     "interface_name" => "Ethernet1/2",
                     "neighbor_id" => "192.0.2.3",
                     "old_state" => old_s,
                     "new_state" => new_s,
                     "observed_at" => now
                   },
                   publish: fn subject, body, _opts ->
                     decoded =
                       if String.starts_with?(subject, "metrics."),
                         do: MetricBatch.decode(body),
                         else: Jason.decode!(body)

                     send(parent, {:igp_loss, proto, subject, decoded})
                     :ok
                   end
                 )

        assert_receive {:igp_loss, ^proto, "metrics.routing.igp",
                        %MetricBatch{
                          metrics: [%{name: "routing.igp.adjacency_up", points: [%{value: +0.0}]}]
                        }}

        assert_receive {:igp_loss, ^proto, "events.ocsf.routing.v1",
                        %{
                          "class_uid" => 4001,
                          "status_id" => 2,
                          "status" => "Failure",
                          "unmapped" => %{
                            "protocol" => ^proto,
                            "old_state" => ^old_s,
                            "new_state" => ^new_s
                          }
                        }}
      end

      assert :ok =
               TelemetryPublisher.publish_igp_transition(
                 %{
                   "protocol" => "ospf",
                   "device_uid" => "sr:core-1",
                   "interface_name" => "Ethernet1/2",
                   "neighbor_id" => "192.0.2.3",
                   "old_state" => "down",
                   "new_state" => "exchangeStart",
                   "observed_at" => now
                 },
                 publish: fn subject, _body, _opts ->
                   send(parent, {:igp_startup, subject})
                   :ok
                 end
               )

      assert_receive {:igp_startup, "metrics.routing.igp"}
      refute_receive {:igp_startup, "events.ocsf.routing.v1"}
    end

    test "BfdFlapTracker propagates history read failures and missing-row updates as errors" do
      now = ~U[2026-12-31 12:00:00Z]

      attrs = %{
        "device_uid" => "sr:edge-1",
        "vrf" => "default",
        "local_ip" => "192.0.2.1",
        "remote_ip" => "192.0.2.2",
        "interface_name" => "Ethernet1/1",
        "old_state" => "up",
        "new_state" => "down",
        "observed_at" => DateTime.to_iso8601(now)
      }

      assert {:error, {:bfd_history_read_failed, :db_timeout}} =
               BfdFlapTracker.record_transition(attrs, repo: FailingHistoryRepo, now: now)

      assert {:error, :bfd_session_not_found} =
               BfdFlapTracker.record_transition(attrs, repo: MissingRowUpdateRepo, now: now)
    end

    test "gNMI routing_control_plane preset defines OpenConfig-backed BGP, IS-IS, OSPF, and BFD subscriptions and mappings" do
      preset = Presets.for_preset(:routing_control_plane)

      subs_by_path = Map.new(preset.subscriptions, &{&1["path"], &1})
      mappings_by_path = Map.new(preset.metric_mappings, &{&1["gnmi_path_pattern"], &1})

      expected_metrics = [
        {"/network-instances/network-instance[name=*]/protocols/protocol[identifier=*][name=*]/bgp/neighbors/neighbor[neighbor-address=*]/afi-safis/afi-safi[afi-safi-name=*]/state/prefixes/received",
         "gnmi.routing.bgp.prefixes_received"},
        {"/network-instances/network-instance[name=*]/protocols/protocol[identifier=*][name=*]/bgp/neighbors/neighbor[neighbor-address=*]/afi-safis/afi-safi[afi-safi-name=*]/state/prefixes/sent",
         "gnmi.routing.bgp.prefixes_sent"},
        {"/network-instances/network-instance[name=*]/protocols/protocol[identifier=*][name=*]/bgp/neighbors/neighbor[neighbor-address=*]/state/messages/received/UPDATE",
         "gnmi.routing.bgp.updates_received"},
        {"/network-instances/network-instance[name=*]/protocols/protocol[identifier=*][name=*]/bgp/neighbors/neighbor[neighbor-address=*]/state/messages/sent/UPDATE",
         "gnmi.routing.bgp.updates_sent"}
      ]

      for {path, metric_name} <- expected_metrics do
        assert %{"mode" => "SAMPLE", "sample_interval_ns" => ns} = Map.get(subs_by_path, path)
        assert ns > 0

        assert %{"signal" => "metric", "metric_name" => ^metric_name} =
                 Map.get(mappings_by_path, path)
      end

      expected_events = [
        {"/network-instances/network-instance[name=*]/protocols/protocol[identifier=*][name=*]/bgp/neighbors/neighbor[neighbor-address=*]/state/session-state",
         "bgp_session_state"},
        {"/network-instances/network-instance[name=*]/protocols/protocol[identifier=*][name=*]/isis/interfaces/interface[interface-id=*]/levels/level[level-number=*]/adjacencies/adjacency[system-id=*]/state/adjacency-state",
         "isis_adjacency_state"},
        {"/network-instances/network-instance[name=*]/protocols/protocol[identifier=*][name=*]/ospfv2/areas/area[identifier=*]/interfaces/interface[id=*]/neighbors/neighbor[router-id=*]/state/adjacency-state",
         "ospf_neighbor_state"},
        {"/network-instances/network-instance[name=*]/protocols/protocol[identifier=*][name=*]/ospfv3/areas/area[identifier=*]/interfaces/interface[id=*]/neighbors/neighbor[router-id=*]/state/adjacency-state",
         "ospfv3_neighbor_state"},
        {"/bfd/interfaces/interface[id=*]/peers/peer[local-discriminator=*]/state/session-state",
         "bfd_session_state"}
      ]

      for {path, event_kind} <- expected_events do
        assert %{"mode" => "ON_CHANGE", "sample_interval_ns" => 0} = Map.get(subs_by_path, path)

        assert %{"signal" => "ocsf_event", "event_kind" => ^event_kind} =
                 Map.get(mappings_by_path, path)
      end

      assert length(preset.subscriptions) == 9
      assert length(preset.metric_mappings) == 9
    end

    test "SyncStatusProjector preserves ospfv3 protocol for OSPFv3 neighbor transitions" do
      observed_at = ~U[2026-12-31 12:00:00.000Z]

      ospfv3_event = %{
        "class_uid" => 4001,
        "time" => DateTime.to_unix(observed_at, :millisecond),
        "message" => "gNMI OSPFv3 neighbor-state transition on sr:core-1: FULL",
        "device" => %{"uid" => "sr:core-1"},
        "unmapped" => %{
          "state" => "FULL",
          "attributes" => %{
            "network_instance" => "default",
            "area" => "0.0.0.0",
            "interface" => "Ethernet1/3",
            "router_id" => "198.51.100.3"
          }
        }
      }

      assert {:ok, parsed} = SyncStatusProjector.parse_routing_event(ospfv3_event)
      assert parsed.event_kind == "ospf_neighbor_state"
      assert parsed.protocol == "ospfv3"
      assert parsed.neighbor_id == "198.51.100.3"
      assert parsed.interface_name == "Ethernet1/3"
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

      assert {:ok, summary} = Queries.bfd_health_summary(repo: FakeRepo, telemetry_backend: :cnpg)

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
                 persist_bfd_state: false,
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
                   send(parent, {:gnmi_bgp_sample, MetricBatch.decode(body)})
                   :ok
                 end
               )

      assert_receive {:sql_query, _sql, upsert_params}
      assert Enum.at(upsert_params, 11) == nil
      assert Enum.at(upsert_params, 14) == nil

      assert_receive {:gnmi_bgp_sample, %MetricBatch{} = sample_batch}
      assert Enum.map(sample_batch.metrics, & &1.name) == ["routing.bgp.session_up"]
      [session_metric] = sample_batch.metrics
      assert Enum.find(session_metric.tags, &(&1.key == "vrf")).value == "64500:10"

      # Processing state-only BMP sample emits only routing.bgp.session_up with canonical VRF
      assert BgpPrecedence.bmp_vrf("64500:10") == "64500:10"
      assert BgpPrecedence.bmp_vrf("0:0") == "default"

      assert :ok =
               TelemetryPublisher.publish_bgp_sample(
                 %{
                   "device_uid" => "sr:edge-1",
                   "vrf" => "64500:10",
                   "peer_ip" => "198.51.100.2",
                   "state" => "established",
                   "source" => "bmp",
                   "observed_at" => now
                 },
                 publish: fn subject, body, _opts ->
                   send(parent, {:bmp_metric_batch, subject, MetricBatch.decode(body)})
                   :ok
                 end
               )

      assert_receive {:bmp_metric_batch, "metrics.routing.bgp",
                      %MetricBatch{metrics: [%{name: "routing.bgp.session_up", tags: bmp_tags}]}}

      assert Enum.find(bmp_tags, &(&1.key == "vrf")).value == "64500:10"

      # list_bgp_peers enriches state-only peers with latest measured gNMI prefix/update/AFI counters per VRF
      Process.put(:fake_routing_all_fn, fn _query ->
        [
          %BgpPeer{
            id: Ash.UUIDv7.generate(),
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
                 ["sr:edge-1", "64500:10", "198.51.100.2", "in", "gnmi", 10_000.0],
                 ["sr:edge-1", "64500:10", "198.51.100.2", "in", "gnmi", 10_000.0],
                 ["sr:edge-1", "64500:10", "198.51.100.2", "in", "gnmi", 10_015.0],
                 ["sr:edge-1", "64500:10", "198.51.100.2", "in", "routing", 0.0],
                 ["sr:edge-1", "64500:10", "198.51.100.2", "in", "routing", 0.0],
                 ["sr:edge-1", "64500:10", "198.51.100.2", "out", "gnmi", 10.0],
                 ["sr:edge-1", "64500:10", "198.51.100.2", "out", "gnmi", 10.0],
                 ["sr:edge-1", "64500:10", "198.51.100.2", "out", "gnmi", 12.0],
                 ["sr:edge-1", "64500:20", "198.51.100.2", "in", "routing", 50.0],
                 ["sr:edge-1", "64500:20", "198.51.100.2", "in", "routing", 99.0]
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

      assert Map.get(sparklines, {"sr:edge-1", "64500:10", "198.51.100.2"}) == %{
               in: [0.0, 15.0],
               out: [0.0, 2.0]
             }

      assert Map.get(sparklines, {"sr:edge-1", "64500:20", "198.51.100.2"}) == %{
               in: [49.0],
               out: []
             }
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

    test "IGP metric tags distinguish L1 and L2 adjacencies on the same neighbor and interface" do
      observed_at = ~U[2026-12-31 12:00:00Z]

      l1 = %{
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

      %MetricBatch{metrics: [m1]} = TelemetryPublisher.build_igp_metric_batch(l1)
      %MetricBatch{metrics: [m2]} = TelemetryPublisher.build_igp_metric_batch(l2)

      assert Enum.find(m1.tags, &(&1.key == "level_or_area")).value == "L1"
      assert Enum.find(m2.tags, &(&1.key == "level_or_area")).value == "L2"
      assert m1.tags != m2.tags
    end

    test "BFD 24-hour flap counting does not truncate active-window transitions at 256" do
      now = ~U[2026-12-31 12:00:00Z]

      prior =
        for i <- 1..287 do
          DateTime.shift(now, minute: -i * 5)
        end

      attrs = %{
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

      assert {:ok, summary} = BfdFlapTracker.record_transition(attrs, repo: FakeRepo)

      assert summary.flaps_24h == 288
      assert summary.flaps_1h == 13
      assert summary.is_flapping

      assert_receive {:bfd_update, params}
      assert Enum.at(params, 6) == 288
      assert length(Enum.at(params, 8)) == 288
    after
      Process.delete(:fake_routing_query_fn)
    end

    test "bfd_health_summary scopes by device/flapping filters and bfd_session_timelines keys per 5-tuple session across CNPG and StarRocks" do
      parent = self()

      Process.put(:fake_routing_query_fn, fn sql, params ->
        send(parent, {:bfd_sql, sql, params})

        cond do
          sql =~ "LEFT JOIN platform.ocsf_devices" ->
            {:ok, %{rows: [["EOS", 1, 0, 1, 1, 5, 14]]}}

          sql =~ "GROUP BY 1, 2, 3, 4, 5" ->
            {:ok,
             %{
               rows: [
                 [
                   "sr:edge-1",
                   "default",
                   "192.0.2.1",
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
                   "sr:edge-1",
                   "default",
                   "192.0.2.10",
                   "192.0.2.2",
                   "Ethernet1/1",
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

      assert {:ok, summary} =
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

      assert_receive {:bfd_sql, os_sql, [%DateTime{}, "sr:edge-1", true]}
      assert os_sql =~ "s.device_uid = $2"
      assert os_sql =~ "s.is_flapping = $3"
      assert_receive {:bfd_sql, period_sql, [%DateTime{}, "sr:edge-1", true]}
      assert period_sql =~ "EXISTS"
      assert period_sql =~ "local_ip"

      sessions = [
        %{
          device_uid: "sr:edge-1",
          vrf: "default",
          local_ip: "192.0.2.1",
          remote_ip: "192.0.2.2",
          interface_name: "Ethernet1/1"
        },
        %{
          device_uid: "sr:edge-1",
          vrf: "default",
          local_ip: "192.0.2.10",
          remote_ip: "192.0.2.2",
          interface_name: "Ethernet1/1"
        }
      ]

      assert {:ok, cnpg_timelines} =
               Queries.bfd_session_timelines(sessions, repo: FakeRepo, telemetry_backend: :cnpg)

      key_a = {"sr:edge-1", "default", "192.0.2.1", "192.0.2.2", "Ethernet1/1"}
      key_b = {"sr:edge-1", "default", "192.0.2.10", "192.0.2.2", "Ethernet1/1"}

      assert Map.fetch!(cnpg_timelines, key_a) == [
               %{period: "1h", up: 2, down: 4, flaps: 5},
               %{period: "24h", up: 10, down: 20, flaps: 14},
               %{period: "7d", up: 100, down: 40, flaps: 22}
             ]

      assert Map.fetch!(cnpg_timelines, key_b) == [
               %{period: "1h", up: 60, down: 0, flaps: 0},
               %{period: "24h", up: 1440, down: 0, flaps: 0},
               %{period: "7d", up: 10_000, down: 0, flaps: 0}
             ]

      assert {:ok, sr_timelines} =
               Queries.bfd_session_timelines(sessions,
                 telemetry_backend: :starrocks,
                 warehouse_query: fn sql ->
                   assert sql =~ "GROUP BY 1, 2, 3, 4, 5"
                   assert sql =~ "$.local_ip"
                   assert sql =~ "'sr:edge-1'"

                   {:ok,
                    %{
                      rows: [
                        [
                          "sr:edge-1",
                          "default",
                          "192.0.2.1",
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

      assert Map.fetch!(sr_timelines, key_a) == [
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

    test "SnapshotIngestor rejects unsupported IGP protocols and L2VPN service types without coercing them" do
      parent = self()

      Process.put(:fake_routing_query_fn, fn sql, params ->
        if sql =~ "INSERT INTO platform.routing_" do
          send(parent, {:inserted, sql, params})
        end

        {:ok, %{num_rows: 1, rows: [], columns: []}}
      end)

      assert :ok =
               SnapshotIngestor.ingest_snapshot(
                 %{
                   device_uid: "sr:edge-1",
                   observed_at: ~U[2026-12-31 12:00:00Z],
                   igp_adjacencies: [
                     %{
                       protocol: "rip",
                       level_or_area: "0.0.0.0",
                       interface_name: "Ethernet1/1",
                       neighbor_id: "192.0.2.2",
                       state: "up"
                     }
                   ],
                   l2vpn_services: [
                     %{
                       service_type: "unknown_vpn",
                       service_name: "SVC-1",
                       oper_state: "up",
                       admin_state: "up"
                     }
                   ]
                 },
                 repo: FakeRepo,
                 publish: fn subject, _body, _opts ->
                   send(parent, {:published, subject})
                   :ok
                 end
               )

      refute_received {:inserted, _, _}
      refute_received {:published, _}
    after
      Process.delete(:fake_routing_query_fn)
    end

    test "SnapshotIngestor rejects incomplete BFD rows missing local_ip and bfd_session_timelines refuses blank-identity fanout" do
      parent = self()

      Process.put(:fake_routing_query_fn, fn sql, params ->
        cond do
          sql =~ "INSERT INTO platform.routing_bfd_sessions" ->
            send(parent, {:bfd_inserted, params})
            {:ok, %{num_rows: 1, rows: [], columns: []}}

          sql =~ "GROUP BY 1, 2, 3, 4, 5" ->
            {:ok,
             %{
               rows: [
                 [
                   "sr:edge-1",
                   "default",
                   "",
                   "",
                   "Ethernet1/1",
                   99,
                   88,
                   77,
                   99,
                   88,
                   77,
                   99,
                   88,
                   77
                 ]
               ]
             }}

          true ->
            {:ok, %{num_rows: 1, rows: [], columns: []}}
        end
      end)

      assert :ok =
               SnapshotIngestor.ingest_snapshot(
                 %{
                   device_uid: "sr:edge-1",
                   observed_at: ~U[2026-12-31 12:00:00Z],
                   bfd_sessions: [
                     %{
                       vrf: "default",
                       local_ip: "",
                       remote_ip: "192.0.2.2",
                       interface_name: "Ethernet1/1",
                       state: "down"
                     }
                   ]
                 },
                 repo: FakeRepo,
                 publish: fn subject, _body, _opts ->
                   send(parent, {:bfd_pub, subject})
                   :ok
                 end
               )

      refute_received {:bfd_inserted, _}
      refute_received {:bfd_pub, _}

      sessions = [
        %{
          device_uid: "sr:edge-1",
          vrf: "default",
          local_ip: "192.0.2.1",
          remote_ip: "192.0.2.2",
          interface_name: "Ethernet1/1"
        }
      ]

      assert {:ok, timelines} =
               Queries.bfd_session_timelines(sessions, repo: FakeRepo, telemetry_backend: :cnpg)

      assert Map.fetch!(
               timelines,
               {"sr:edge-1", "default", "192.0.2.1", "192.0.2.2", "Ethernet1/1"}
             ) ==
               [
                 %{period: "1h", up: 0, down: 0, flaps: 0},
                 %{period: "24h", up: 0, down: 0, flaps: 0},
                 %{period: "7d", up: 0, down: 0, flaps: 0}
               ]
    after
      Process.delete(:fake_routing_query_fn)
    end

    test "BFD queries propagate CNPG and StarRocks failures instead of returning empty results and ignore non-canonical is_flapping" do
      parent = self()

      Process.put(:fake_routing_query_fn, fn sql, params ->
        send(parent, {:bfd_filter_check, sql, params})
        {:ok, %{rows: []}}
      end)

      assert {:ok, []} =
               Queries.list_bfd_sessions(%{"is_flapping" => "true"}, repo: FakeRepo)

      assert_receive {:bfd_filter_check, list_sql, [%DateTime{}, 100, 0]}
      refute list_sql =~ "s.is_flapping ="

      assert {:ok, _summary} =
               Queries.bfd_health_summary(%{"is_flapping" => "true"},
                 repo: FakeRepo,
                 telemetry_backend: :cnpg
               )

      assert_receive {:bfd_filter_check, summary_sql, [%DateTime{}]}
      refute summary_sql =~ "s.is_flapping ="
      assert_receive {:bfd_filter_check, _period_sql, []}

      Process.put(:fake_routing_query_fn, fn _sql, _params ->
        {:error, :db_unavailable}
      end)

      assert {:error, :db_unavailable} = Queries.list_bfd_sessions(%{}, repo: FakeRepo)

      assert {:error, :db_unavailable} =
               Queries.bfd_health_summary(%{}, repo: FakeRepo, telemetry_backend: :cnpg)

      sessions = [
        %{
          device_uid: "sr:edge-1",
          vrf: "default",
          local_ip: "192.0.2.1",
          remote_ip: "192.0.2.2",
          interface_name: "Ethernet1/1"
        }
      ]

      assert {:error, :db_unavailable} =
               Queries.bfd_session_timelines(sessions, repo: FakeRepo, telemetry_backend: :cnpg)

      assert {:error, :starrocks_timeout} =
               Queries.bfd_session_timelines(sessions,
                 telemetry_backend: :starrocks,
                 warehouse_query: fn _sql -> {:error, :starrocks_timeout} end
               )

      Process.put(:fake_routing_query_fn, fn sql, _params ->
        if sql =~ "LEFT JOIN platform.ocsf_devices" do
          {:ok, %{rows: [["EOS", 1, 1, 0, 0, 0, 0]]}}
        else
          {:ok, %{rows: [["sr:edge-1", "default", "192.0.2.1", "192.0.2.2", "Ethernet1/1"]]}}
        end
      end)

      assert {:error, :starrocks_timeout} =
               Queries.bfd_health_summary(%{},
                 repo: FakeRepo,
                 telemetry_backend: :starrocks,
                 warehouse_query: fn _sql -> {:error, :starrocks_timeout} end
               )

      assert {:error, :starrocks_timeout} =
               Queries.bfd_health_summary(%{"device_uid" => "sr:edge-1"},
                 repo: FakeRepo,
                 telemetry_backend: :starrocks,
                 warehouse_query: fn _sql -> {:error, :starrocks_timeout} end
               )
    after
      Process.delete(:fake_routing_query_fn)
    end
  end
end
