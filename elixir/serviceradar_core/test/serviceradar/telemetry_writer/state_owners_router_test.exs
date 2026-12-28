defmodule ServiceRadar.TelemetryWriter.StateOwnersRouterTest.FakeRepo do
  @moduledoc false
  def query(sql, params), do: Process.get(:fake_router_repo_query).(sql, params)

  def query!(sql, params),
    do:
      (
        {:ok, result} = query(sql, params)
        result
      )
end

defmodule ServiceRadar.TelemetryWriter.StateOwnersRouterTest do
  use ExUnit.Case, async: true

  import Bitwise

  alias ServiceRadar.TelemetryWriter.StateOwners.AnalyticsOwner.Defaults, as: AnalyticsDefaults
  alias ServiceRadar.TelemetryWriter.StateOwners.AnalyticsOwner.InventoryDefaults
  alias ServiceRadar.TelemetryWriter.StateOwners.PromotionAlertOwner
  alias ServiceRadar.TelemetryWriter.StateOwners.Router
  alias ServiceRadar.TelemetryWriter.StateOwnersRouterTest.FakeRepo
  alias ServiceRadar.TelemetryWriter.StateStreamSpec

  # StateFamily enum value => {subject token, StateInput oneof field number},
  # transcribed from proto/writer/telemetry_writer.proto and
  # StateFamily::subject_token in rust/telemetry-proto/src/writer/mod.rs.
  @proto_families %{
    1 => {"service_catalog", 10},
    2 => {"promotion_alert", 11},
    3 => {"device_snmp_fact", 12},
    4 => {"interface_host_observation", 13},
    5 => {"trace_summary_refresh", 14},
    6 => {"netflow_interface_cache", 15},
    7 => {"bgp_routing_observation", 16},
    8 => {"mtr_path_observation", 17},
    9 => {"adhoc_scan_result", 18},
    10 => {"exposure_delivery", 19},
    11 => {"trivy_report", 20},
    12 => {"k8s_node_snapshot", 21},
    13 => {"k8s_public_endpoints", 22},
    14 => {"bmp_router_state", 23},
    15 => {"bmp_peer_session", 24},
    16 => {"analytics_prediction", 25},
    17 => {"analytics_inventory", 26},
    18 => {"edge_record_ledger", 27}
  }

  @leased ~w(trivy_report k8s_public_endpoints bmp_router_state bmp_peer_session
             analytics_prediction analytics_inventory)

  describe "Router wire decoding" do
    test "maps every StateFamily enum and payload oneof to the Rust subject token" do
      expected = for {_enum, {token, _field}} <- @proto_families, do: String.to_atom(token)
      assert Enum.sort(Router.families()) == Enum.sort(expected)

      assert Enum.sort(Router.block_leased_families()) ==
               @leased |> Enum.map(&String.to_atom/1) |> Enum.sort()

      parent = self()

      for {enum, {token, field}} <- @proto_families do
        family = String.to_atom(token)
        bytes = envelope(enum, 9, "idem-#{token}", field, <<>>, uint(6, 4242))

        opts = [
          handlers: %{family => fn p, o -> send(parent, {family, p, o[:envelope]}) && :ok end},
          lease: %{fencing_token: 1, holder_id: "core-a"},
          current_lease: %{fencing_token: 1, holder_id: "core-a"}
        ]

        assert {:ok, %{family: ^family, status: :applied, block: 9}} = Router.route(bytes, opts)
        assert_received {^family, payload, %{source_sequence: 4242, block: 9}}
        assert is_map(payload)
      end
    end

    test "decodes payload fields, including fixed64 doubles, optionals, and repeated headers" do
      promo =
        str(1, "rule-7") <>
          str(2, "event-9") <>
          str(5, "Disk full") <>
          str(7, "High") <> uint(8, 4) <> uint(11, 1_700_000_000_000_000_000)

      assert {:ok, %{family: :promotion_alert, payload: p}} =
               Router.decode_state_input(envelope(2, 3, "k", 11, promo))

      assert p.promotion_rule_id == "rule-7"
      assert p.event_id == "event-9"
      assert p.title == "Disk full"
      assert p.severity_id == 4
      assert p.event_timestamp_ns == 1_700_000_000_000_000_000

      scan =
        str(1, "8d0b3c56-6e43-4f43-9a3b-0c2a9e1d5f10") <>
          uint(8, 443) <> uint(9, 1) <> f64(10, 12.5) <> str(11, "https")

      assert {:ok, %{payload: s}} = Router.decode_state_input(envelope(9, 0, "k", 18, scan))
      assert s.port == 443
      assert s.available == true
      assert s.response_ms == 12.5
      assert s.service == "https"

      assert {:ok, %{payload: unset}} =
               Router.decode_state_input(envelope(9, 0, "k", 18, str(1, "x")))

      assert unset.port == nil
      assert unset.response_ms == nil

      ledger =
        str(1, "scope") <>
          uint(4, 18_000_000_000_000_000_000) <>
          str(6, String.duplicate("ab", 32)) <>
          str(8, <<0, 1, 2>>) <>
          str(10, str(1, "Nats-Msg-Id") <> str(2, "a")) <>
          str(10, str(1, "Nats-Msg-Id") <> str(2, "b")) <>
          str(11, String.duplicate("cd", 32))

      assert {:ok, %{payload: l}} = Router.decode_state_input(envelope(18, 0, "k", 27, ledger))
      assert l.sequence == 18_000_000_000_000_000_000
      assert l.digest == String.duplicate("ab", 32)
      assert l.semantic_envelope_sha256 == String.duplicate("cd", 32)
      assert l.decoded_payload == <<0, 1, 2>>
      assert l.headers == [{"Nats-Msg-Id", "a"}, {"Nats-Msg-Id", "b"}]
    end

    test "skips unknown varint, fixed32, fixed64 and length-delimited fields" do
      unknown = uint(40, 7) <> f32(41, 0xDEADBEEF) <> f64(42, 1.0) <> str(43, "ignored")
      bytes = envelope(1, 0, "k", 10, str(1, "logs") <> f32(9, 1) <> f64(8, 2.0), unknown)

      assert {:ok, %{family: :service_catalog, payload: %{signal: "logs"}}} =
               Router.decode_state_input(bytes)
    end

    test "rejects family/payload disagreement, a missing payload, and truncation" do
      mismatched = envelope(2, 0, "k", 16, str(1, "bgp:obs"))

      assert {:error, {:family_payload_mismatch, mismatch}} = Router.route(mismatched)
      assert mismatch == %{family: :promotion_alert, payload: :bgp_routing_observation}

      no_payload = uint(1, 2) <> uint(2, 1) <> str(3, "k")
      assert {:error, :missing_payload} = Router.route(no_payload)

      whole = envelope(1, 0, "k", 10, str(1, "logs"))
      truncated = binary_part(whole, 0, byte_size(whole) - 1)
      assert {:error, {:invalid_protobuf, _}} = Router.route(truncated)

      assert {:error, {:unknown_family, 99}} =
               Router.route(uint(1, 99) <> uint(2, 1) <> str(3, "k") <> str(10, ""))
    end

    test "validates contract version, idempotency key, and block" do
      assert {:error, {:unsupported_contract_version, 2}} =
               Router.route(envelope(1, 0, "k", 10, <<>>, <<>>, 2))

      assert {:error, :missing_idempotency_key} = Router.route(envelope(1, 0, "  ", 10, <<>>))
      assert {:error, {:invalid_block, 128}} = Router.route(envelope(1, 128, "k", 10, <<>>))
    end

    test "rejects leases whose family or block disagree with the envelope" do
      bytes = envelope(11, 5, "k", 20, str(1, "8d0b3c56-6e43-4f43-9a3b-0c2a9e1d5f10"))
      handlers = %{trivy_report: fn _p, _o -> :ok end}

      assert {:error, :missing_block_lease} = Router.route(bytes, handlers: handlers)

      assert {:error, {:lease_block_mismatch, %{lease: 6, envelope: 5}}} =
               Router.route(bytes,
                 handlers: handlers,
                 lease: %{block: 6, fencing_token: 3, holder_id: "core-a"}
               )

      other_family = %{family: "bmp_peer_session", block: 5, fencing_token: 3, holder_id: "a"}

      assert {:error,
              {:lease_family_mismatch, %{lease: "bmp_peer_session", envelope: :trivy_report}}} =
               Router.route(bytes, handlers: handlers, lease: other_family)

      assert {:error, {:stale_fencing_token, %{incoming: 2, current: 3}}} =
               Router.route(bytes,
                 handlers: handlers,
                 lease: %{family: :trivy_report, block: 5, fencing_token: 2, holder_id: "core-a"},
                 current_lease: %{fencing_token: 3, holder_id: "core-b"}
               )

      assert {:ok, %{status: :applied}} =
               Router.route(bytes,
                 handlers: handlers,
                 lease: %{family: "trivy_report", block: 5, fencing_token: 3, holder_id: "core-b"},
                 current_lease: %{fencing_token: 3, holder_id: "core-b"}
               )

      # Family-wide block-0 lease authorizes envelopes from any wire block (0..127)
      # while verifying fencing token and holder against block 0.
      assert {:ok, %{status: :applied, block: 5}} =
               Router.route(bytes,
                 handlers: handlers,
                 lease: %{
                   family: :trivy_report,
                   block: 0,
                   family_wide: true,
                   fencing_token: 4,
                   holder_id: "core-a"
                 },
                 lease_lookup_fn: fn :trivy_report, 0 ->
                   %{family: :trivy_report, block: 0, fencing_token: 4, holder_id: "core-a"}
                 end
               )

      assert {:error, {:stale_fencing_token, %{incoming: 4, current: 5}}} =
               Router.route(bytes,
                 handlers: handlers,
                 lease: %{
                   family: :trivy_report,
                   block: 0,
                   family_wide: true,
                   fencing_token: 4,
                   holder_id: "core-a"
                 },
                 lease_lookup_fn: fn :trivy_report, 0 ->
                   %{family: :trivy_report, block: 0, fencing_token: 5, holder_id: "core-b"}
                 end
               )
    end

    test "route_snmp_fact_batch persists valid messages in one fenced write call" do
      defmodule FakeFence do
        @moduledoc false
        def pin_batch(uids), do: Map.new(uids, &{&1, 1})

        def fenced_write(pins, _pipeline, fun) do
          send(self(), {:fenced_batch, Map.keys(pins)})
          {:ok, result} = fun.(MapSet.new())
          {:ok, {result, MapSet.new()}}
        end

        def abandon(_pins, _pipeline), do: :ok
        def take_retained(pins, _pipeline), do: {pins, MapSet.new()}
      end

      parent = self()
      seen = start_supervised!({Agent, fn -> MapSet.new() end})

      write_snmp_fn = fn rows ->
        send(parent, {:snmp_rows, rows})
        :ok
      end

      fact_body = fn key, uid, oid ->
        payload =
          str(1, uid) <>
            str(5, Jason.encode!([%{"oid" => oid, "oid_name" => "sysDescr", "value" => "ok"}]))

        envelope(3, 0, key, 12, payload)
      end

      bad_facts = envelope(3, 0, "k-bad", 12, str(1, "sr:dev-bad") <> str(5, "[]"))

      opts = [
        idempotency_seen_fn: fn fam, key ->
          Agent.get(seen, &MapSet.member?(&1, {fam, key}))
        end,
        idempotency_record_fn: fn fam, key ->
          Agent.update(seen, &MapSet.put(&1, {fam, key}))
        end,
        handler_opts: [
          fence_mod: FakeFence,
          repo: FakeRepo,
          write_snmp_fn: write_snmp_fn
        ]
      ]

      Process.put(:fake_router_repo_query, fn _sql, _params -> {:ok, %{rows: []}} end)

      assert [true, true, false] =
               Router.route_snmp_fact_batch(
                 [
                   fact_body.("k-1", "sr:dev-1", "1.3.6.1.2.1.1.1.0"),
                   fact_body.("k-2", "sr:dev-2", "1.3.6.1.2.1.1.2.0"),
                   bad_facts
                 ],
                 opts
               )

      assert_received {:fenced_batch, uids}
      assert Enum.sort(uids) == ["sr:dev-1", "sr:dev-2"]
      assert_received {:snmp_rows, rows}
      assert length(rows) == 2
      refute_received {:snmp_rows, _}

      # Replaying already-recorded keys skips the write and ACKs.
      assert [true, true] =
               Router.route_snmp_fact_batch(
                 [
                   fact_body.("k-1", "sr:dev-1", "1.3.6.1.2.1.1.1.0"),
                   fact_body.("k-2", "sr:dev-2", "1.3.6.1.2.1.1.2.0")
                 ],
                 opts
               )

      refute_received {:snmp_rows, _}
    end

    test "records idempotency only after the handler succeeds" do
      seen = start_supervised!({Agent, fn -> MapSet.new() end})
      bytes = envelope(1, 0, "idem-1", 10, str(1, "logs"))

      opts = fn result ->
        [
          handlers: %{service_catalog: fn _p, _o -> result end},
          idempotency_seen_fn: fn fam, key ->
            Agent.get(seen, &MapSet.member?(&1, {fam, key}))
          end,
          idempotency_record_fn: fn fam, key ->
            Agent.update(seen, &MapSet.put(&1, {fam, key}))
          end
        ]
      end

      assert {:error, :boom} = Router.route(bytes, opts.({:error, :boom}))
      assert {:ok, %{status: :applied}} = Router.route(bytes, opts.({:ok, 1}))
      assert {:ok, %{status: :duplicate}} = Router.route(bytes, opts.({:error, :unreached}))
    end
  end

  describe "StateStreamSpec subjects" do
    test "zero-pads blocks to three digits exactly like partition::state_input_subject" do
      assert StateStreamSpec.subject_for("promotion_alert", 7) == "state.v1.promotion_alert.b007"
      assert StateStreamSpec.subject_for("trivy_report", 42) == "state.v1.trivy_report.b042"

      assert StateStreamSpec.subject_for("edge_record_ledger", 0) ==
               "state.v1.edge_record_ledger.b000"

      assert StateStreamSpec.subject_for("bmp_peer_session", 127) ==
               "state.v1.bmp_peer_session.b127"

      {:ok, leased} = StateStreamSpec.durable_spec("trivy_report")
      assert leased.filter_subject == "state.v1.trivy_report.>"
      assert leased.durable_name == "state-v1-trivy_report"
      assert leased.block == 0
      assert leased.family_wide == true
      assert leased.max_deliver == -1

      assert Enum.sort(StateStreamSpec.leased_families()) == Enum.sort(@leased)
      assert length(StateStreamSpec.shared_families()) == 12
      assert length(StateStreamSpec.all_durable_specs()) == 18
    end
  end

  describe "PromotionAlertOwner.fire_key/3" do
    test "matches the Rust golden vectors and an independent RFC 9562 UUIDv7 derivation" do
      oid = uuid_bytes("6ba7b812-9dad-11d1-80b4-00c04fd430c8")
      namespace = uuidv5(oid, "serviceradar.promotion_alert.fire_key.v1")
      ts_a = 1_765_500_000_123
      ts_b = 1_765_500_000_456

      assert format(namespace) == "b06a7de9-f7ea-5731-b298-5737fa0dc4db"
      assert PromotionAlertOwner.namespace() == namespace

      assert PromotionAlertOwner.fire_key("promo-rule-1", "event-1", ts_a) ==
               "019b1000-177b-7574-b64c-489b9a9fc950"

      embedded_v7 = "019b1000-18c8-73fa-ad50-7320d341278e"

      assert PromotionAlertOwner.fire_key("promo-rule-1", embedded_v7, ts_a) ==
               "019b1000-18c8-7018-b107-8b7d39908632"

      assert PromotionAlertOwner.fire_key("promo-rule-1", embedded_v7, ts_a) ==
               PromotionAlertOwner.fire_key("promo-rule-1", embedded_v7, 0)

      for {rule, event, ts} <- [
            {"rule-high-sev-001", "evt-42", ts_a},
            {"", "x", ts_b},
            {"ab", "c", ts_a}
          ] do
        name = <<byte_size(rule)::32-big, rule::binary, byte_size(event)::32-big, event::binary>>

        assert PromotionAlertOwner.fire_key(rule, event, ts) ==
                 format(uuidv7(ts, namespace, name))
      end

      assert PromotionAlertOwner.fire_key("promo-rule-1", "event-1", ts_a) <
               PromotionAlertOwner.fire_key("promo-rule-1", "event-1", ts_b)

      refute PromotionAlertOwner.fire_key("ab", "c", ts_a) ==
               PromotionAlertOwner.fire_key("a", "bc", ts_a)
    end
  end

  describe "AnalyticsOwner defaults DB contracts (R16, R17, R18)" do
    test "current_fence queries version_fence by primary key in platform.analytics_inventory_fences and propagates errors" do
      parent = self()

      Process.put(:fake_router_repo_query, fn sql, params ->
        send(parent, {:fence_query, sql, params})
        {:ok, %{rows: [[3]]}}
      end)

      assert {:ok, 3} = InventoryDefaults.current_fence("CVE-2026-0001", FakeRepo)
      assert_received {:fence_query, sql, ["CVE-2026-0001"]}
      assert sql =~ "platform.analytics_inventory_fences"
      assert sql =~ "WHERE finding_id = $1::text"
      refute sql =~ "platform.ocsf_events"

      Process.put(:fake_router_repo_query, fn _sql, _params -> {:ok, %{rows: []}} end)
      assert {:ok, nil} = InventoryDefaults.current_fence("CVE-2026-0001", FakeRepo)

      Process.put(:fake_router_repo_query, fn _sql, _params -> {:error, :db_unavailable} end)

      assert {:error, :db_unavailable} =
               InventoryDefaults.current_fence("CVE-2026-0001", FakeRepo)

      assert {:error, {:invalid_finding_id, "  "}} =
               InventoryDefaults.current_fence("  ", FakeRepo)
    end

    test "upsert_finding persists fence state in platform.analytics_inventory_fences and builds OCSF events" do
      parent = self()
      ts_ns = 1_765_500_000_123_000_000

      Process.put(:fake_router_repo_query, fn sql, params ->
        send(parent, {:upsert_finding, sql, params})
        {:ok, %{num_rows: 1}}
      end)

      vuln_payload = %{
        entity_key: "sr:dev-1",
        finding_id: "CVE-2026-0001",
        version_fence: 3,
        observed_at_ns: ts_ns,
        payload_json:
          Jason.encode!(%{
            "event_type" => "vulnerability_assessment",
            "status" => "resolved",
            "severity" => "high",
            "device_uid" => "sr:dev-1"
          })
      }

      assert {:ok,
              %{
                id: event_id,
                producer_kind: "vulnerability_assessment",
                class_uid: 2002,
                category_uid: 2,
                type_uid: 200_203,
                activity_id: 3,
                activity_name: "Close",
                severity_id: 4,
                status: "resolved",
                unmapped: unmapped
              }} = InventoryDefaults.upsert_finding(vuln_payload, FakeRepo)

      assert event_id == "019b1000-177b-7a1e-bab5-602e422df0f9"

      assert_received {:upsert_finding, sql,
                       [
                         "CVE-2026-0001",
                         3,
                         id_bin,
                         "resolved",
                         nil,
                         %DateTime{}
                       ]}

      assert sql =~ "INSERT INTO platform.analytics_inventory_fences"
      refute sql =~ "platform.ocsf_events"
      assert Ecto.UUID.load!(id_bin) == event_id
      assert unmapped["finding_id"] == "CVE-2026-0001"
      assert unmapped["finding_version"] == 3

      key = "019b1000-0000-7000-8000-0000000000a1"

      for {version, expected} <- [
            {1, "019b1000-177b-7817-8d1e-b0b6f4fbc340"},
            {2, "019b1000-177b-7e36-812d-b8348f9982a4"},
            {3, "019b1000-177b-7744-b0f6-88222340ff3b"},
            {1, "019b1000-177b-7817-8d1e-b0b6f4fbc340"}
          ] do
        payload = %{vuln_payload | finding_id: key, version_fence: version}

        assert {:ok, %{id: ^expected, finding_id: ^key}} =
                 InventoryDefaults.upsert_finding(payload, FakeRepo)

        assert_received {:upsert_finding, _, _}
      end

      pkg_payload = %{
        entity_key: "sr:dev-2",
        finding_id: "inventory:agent-1:scan-1:added:hash",
        version_fence: 1,
        observed_at_ns: ts_ns,
        payload_json: Jason.encode!(%{"event_type" => "added", "message" => "pkg added"})
      }

      assert {:ok,
              %{
                id: pkg_id,
                producer_kind: "package_change",
                class_uid: 1008,
                category_uid: 1,
                type_uid: 100_801,
                activity_id: 1,
                activity_name: "Causal Signal",
                status: "added",
                message: "pkg added"
              }} = InventoryDefaults.upsert_finding(pkg_payload, FakeRepo)

      assert String.at(pkg_id, 14) == "7"
      assert String.at(pkg_id, 19) in ["8", "9", "a", "b"]

      assert_received {:upsert_finding, _sql,
                       [
                         "inventory:agent-1:scan-1:added:hash",
                         1,
                         _,
                         "added",
                         nil,
                         %DateTime{}
                       ]}
    end

    test "replay emits only committed transitions and duplicate inserts are idempotent" do
      Process.put(:fake_router_repo_query, fn _sql, params ->
        case params do
          [_, _, "sr:dev-1:cpu", _, _, "open", _, 300, _, _, "pred:sr:dev-1:root_cause"] ->
            {:ok, %{rows: [["ep-1", "open", 0, true]]}}

          ["ep-1", observed_at, "edge:ep-1", "open"] ->
            send(self(), {:lookup, observed_at})
            {:ok, %{rows: [[Process.get(:transition_committed, false)]]}}

          ["ep-1", _, _, _, _, observed_at, "open", _, _, "edge:ep-1"] ->
            send(self(), {:insert, observed_at})
            {:ok, %{rows: []}}
        end
      end)

      payload = %{
        series_key: "sr:dev-1:cpu",
        transition_kind: "open",
        severity: "high",
        observed_at_ns: 1_765_500_000_123_000_000,
        payload_json: Jason.encode!(%{"event_identity" => "pred:sr:dev-1:root_cause"})
      }

      ctx = %{series_key: "sr:dev-1:cpu", transition: "open", flap_window_seconds: 300}

      expected_time = DateTime.from_unix!(payload.observed_at_ns, :nanosecond)

      for committed <- [false, true] do
        Process.put(:transition_committed, committed)

        assert {:ok, %{replayed?: true, emit_transition?: ^committed, episode_uid: "ep-1"}} =
                 AnalyticsDefaults.upsert_episode(payload, ctx, FakeRepo)

        assert_received {:lookup, ^expected_time}
      end

      rec = AnalyticsDefaults.build_transition_record(payload, ctx, %{episode_uid: "ep-1"})
      assert {:ok, :duplicate} = AnalyticsDefaults.insert_transition(rec, %{}, FakeRepo)
      assert_received {:insert, ^expected_time}
    end

    test "handles scalar string fields where nested maps are expected without raising FunctionClauseError" do
      parent = self()
      ts_ns = 1_765_500_000_123_000_000

      Process.put(:fake_router_repo_query, fn _sql, params ->
        send(parent, {:repo_params, params})

        case params do
          [_, _, "sr:dev-str:cpu", detector, device_uid, "open", _, 300, _, _, _] ->
            assert detector == "edge-collector-a"
            assert device_uid == "sr:dev-str"
            {:ok, %{rows: [["ep-str", "", nil, false]]}}

          _ ->
            {:ok, %{num_rows: 1}}
        end
      end)

      meta = %{
        "source" => "anomaly",
        "collector" => "edge-collector-a",
        "producer_id" => "edge-agent-a",
        "explainability" => "not-a-map",
        "anomaly" => "also-not-a-map",
        "device" => "still-not-a-map",
        "source_identity" => "not-a-map",
        "device_uid" => "sr:dev-str",
        "message" => "CPU spike"
      }

      payload = %{
        series_key: "sr:dev-str:cpu",
        transition_kind: "open",
        severity: "high",
        observed_at_ns: ts_ns,
        payload_json: Jason.encode!(meta)
      }

      ctx = %{
        series_key: "sr:dev-str:cpu",
        transition: "open",
        flap_window_seconds: 300,
        source_subject: "signals.analytics.predictions.example"
      }

      assert {:ok, decision} = AnalyticsDefaults.upsert_episode(payload, ctx, FakeRepo)
      assert decision.detector == "edge-collector-a"
      assert decision.device_uid == "sr:dev-str"

      record = AnalyticsDefaults.build_transition_record(payload, ctx, decision)
      assert record.detector == "edge-collector-a"
      assert record.device_uid == "sr:dev-str"
      assert record.reason == "CPU spike"
      assert record.producer_uid == "edge-agent-a"

      event = AnalyticsDefaults.build_prediction_event(record, payload, ctx, decision)
      assert event.device == %{uid: "sr:dev-str"}
      assert event.detector == "edge-collector-a"
      assert event.producer_uid == "edge-agent-a"
      assert event.reason == "CPU spike"

      finding_payload = %{
        entity_key: "sr:dev-str",
        finding_id: "CVE-2026-0099",
        version_fence: 1,
        observed_at_ns: ts_ns,
        payload_json: Jason.encode!(%{"device" => "not-a-map", "device_uid" => "sr:dev-str"})
      }

      assert {:ok, %{device: %{uid: "sr:dev-str"}}} =
               InventoryDefaults.upsert_finding(finding_payload, FakeRepo)

      assert_received {:repo_params, _}
      assert_received {:repo_params, _}
    end
  end

  defp uuidv5(namespace, name) do
    <<head::binary-size(6), b6, b7, b8, rest::binary-size(7), _::binary>> =
      :crypto.hash(:sha, namespace <> name)

    <<head::binary, (b6 &&& 0x0F) ||| 0x50, b7, (b8 &&& 0x3F) ||| 0x80, rest::binary>>
  end

  defp uuidv7(ts_ms, namespace, name) do
    <<_high4::4, rand_a::12, _top2::2, rand_b::62, _::bitstring>> =
      :crypto.hash(:sha256, namespace <> name)

    <<ts_ms::48-big, 7::4, rand_a::12, 2::2, rand_b::62>>
  end

  defp uuid_bytes(text), do: text |> String.replace("-", "") |> Base.decode16!(case: :lower)

  defp format(
         <<a::binary-size(4), b::binary-size(2), c::binary-size(2), d::binary-size(2),
           e::binary-size(6)>>
       ) do
    Enum.map_join([a, b, c, d, e], "-", &Base.encode16(&1, case: :lower))
  end

  defp envelope(family, block, key, payload_field, payload, extra \\ <<>>, version \\ 1) do
    uint(1, family) <>
      uint(2, version) <>
      str(3, key) <>
      uint(4, block) <>
      str(5, "TELEMETRY_V1") <> extra <> str(payload_field, payload)
  end

  defp varint(n) when n < 0x80, do: <<n>>
  defp varint(n), do: <<0x80 ||| (n &&& 0x7F)>> <> varint(n >>> 7)

  defp tag(field, wire_type), do: varint(field <<< 3 ||| wire_type)
  defp uint(field, n), do: tag(field, 0) <> varint(n)
  defp str(field, bytes), do: tag(field, 2) <> varint(byte_size(bytes)) <> bytes
  defp f64(field, x), do: tag(field, 1) <> <<x::float-little-64>>
  defp f32(field, n), do: tag(field, 5) <> <<n::little-32>>
end
