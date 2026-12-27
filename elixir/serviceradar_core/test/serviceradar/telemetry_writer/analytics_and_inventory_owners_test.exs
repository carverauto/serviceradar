defmodule ServiceRadar.TelemetryWriter.AnalyticsAndInventoryOwnersTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.Observability.RuleIndexNif
  alias ServiceRadar.TelemetryWriter.StateOwners.AnalyticsOwner
  alias ServiceRadar.TelemetryWriter.StateOwners.InventoryAndTelemetryOwners, as: Owners
  alias ServiceRadar.TelemetryWriter.StateOwners.Router

  describe "AnalyticsOwner" do
    test "commits transition before publishing, withholds rate commit on publish failure, and never rate-limits clears" do
      parent = self()

      tx = fn fun ->
        r = fun.()
        send(parent, :tx_committed)
        {:ok, r}
      end

      decision = fn _p, _c -> {:ok, %{episode_uid: "ep", emit_transition?: true}} end

      base = [
        envelope: %{source_subject: "signals.analytics.predictions.example"},
        tx_fn: tx,
        upsert_episode_fn: decision,
        insert_transition_fn: fn rec, _d ->
          send(parent, {:inserted, rec.transition})
          {:ok, :inserted}
        end,
        publish_transition_fn: fn subj, ev ->
          send(parent, {:published, subj, ev})
          :ok
        end,
        rate_count_fn: fn _ -> 99 end,
        commit_rate_guard_fn: fn r ->
          send(parent, {:rate_committed, r})
          :ok
        end,
        rate_limit_per_hour: 1
      ]

      for kind <- ["anomaly_clear", "anomaly_drift_clear", "cleared"] do
        json =
          Jason.encode!(%{
            device_uid: "sr:dev-1",
            signal_type: "prediction",
            event_type: "anomaly",
            anomaly: %{state: kind, series_key: "s"}
          })

        assert {:ok,
                %{
                  transition: "clear",
                  emitted?: true,
                  transition_inserted?: true,
                  published?: true
                }} =
                 AnalyticsOwner.apply_prediction(
                   %{series_key: "s", transition_kind: kind, payload_json: json},
                   base
                 )

        assert_received {:inserted, "clear"}
        assert_received :tx_committed
        assert_received {:published, "events.analytics.prediction.transition", event}
        assert event.log_name == "signals.analytics.predictions.example"
        assert event.device.uid == "sr:dev-1"
        assert event.unmapped["signal_type"] == "prediction"
        assert event.unmapped["event_type"] == "anomaly"
        assert event.unmapped["anomaly"]["state"] == kind

        assert_seeded_match(
          event,
          "causal_prediction_health_finding",
          true,
          "device=sr:dev-1|anomaly.series_key=s"
        )
      end

      assert {:ok, %{transition: "open", emitted?: false, published?: false}} =
               AnalyticsOwner.apply_prediction(
                 %{series_key: "s", transition_kind: "anomaly_open"},
                 base
               )

      fail_pub =
        base
        |> Keyword.put(:rate_count_fn, fn _ -> 0 end)
        |> Keyword.put(:publish_transition_fn, fn _s, _e -> {:error, :nats_down} end)

      assert {:error, {:prediction_publish_failed, :nats_down}} =
               AnalyticsOwner.apply_prediction(
                 %{series_key: "s", transition_kind: "open"},
                 fail_pub
               )

      refute_received {:rate_committed, _}

      replay =
        base
        |> Keyword.put(:rate_count_fn, fn _ -> 0 end)
        |> Keyword.put(:upsert_episode_fn, fn _p, _c ->
          {:ok, %{episode_uid: "ep", emit_transition?: true, replayed?: true}}
        end)

      assert {:ok, %{replayed?: true, published?: true, rate_guard_committed?: true}} =
               AnalyticsOwner.apply_prediction(
                 %{series_key: "s", transition_kind: "open"},
                 replay
               )

      assert_received {:rate_committed, %{"s" => _}}

      failing = Keyword.put(base, :upsert_episode_fn, fn _p, _c -> {:error, :db} end)

      assert {:error, {:analytics_prediction_failed, {:prediction_upsert_failed, :db}}} =
               AnalyticsOwner.apply_prediction(
                 %{series_key: "s", transition_kind: "open"},
                 failing
               )
    end

    test "enforces max committed fence, propagates lookup errors, and publishes after lock commit" do
      parent = self()

      lock = fn key, fun ->
        send(parent, {:lock, key})
        result = fun.()
        send(parent, :committed)
        result
      end

      inv = %{
        payload_json:
          Jason.encode!(%{
            signal_type: "inventory",
            event_type: "vulnerability_assessment",
            assessment_status: "active",
            assessment: "confirmed",
            disposition: "affected",
            finding_status: "open",
            package: %{identity_key: "pkg-a"},
            cve_id: "CVE-2026-0001"
          }),
        entity_key: "sr:dev-1",
        finding_id: "CVE-2026-0001",
        observed_at_ns: 1_700_000_000_000_000_000,
        version_fence: 2
      }

      assert {:ok,
              %{status: :stale_fence, incoming_fence: 2, current_fence: 3, published?: false}} =
               AnalyticsOwner.apply_inventory(inv,
                 acquire_lock_fn: lock,
                 current_fence_fn: fn _ -> {:ok, 3} end,
                 upsert_finding_fn: fn _ -> flunk("stale fence must not upsert") end,
                 publish_event_fn: fn _, _ -> flunk("stale fence must not publish") end
               )

      assert {:error, {:fence_lookup_failed, :db_down}} =
               AnalyticsOwner.apply_inventory(inv,
                 acquire_lock_fn: lock,
                 current_fence_fn: fn _ -> {:error, :db_down} end,
                 upsert_finding_fn: fn _ -> flunk("lookup failure must not upsert") end,
                 publish_event_fn: fn _, _ -> flunk("lookup failure must not publish") end
               )

      flush_mailbox()

      assert {:ok, %{status: :applied, published?: true}} =
               AnalyticsOwner.apply_inventory(%{inv | version_fence: 3},
                 envelope: %{
                   source_subject: "signals.analytics.inventory.vulnerability_assessment"
                 },
                 acquire_lock_fn: lock,
                 current_fence_fn: fn _ -> {:ok, 3} end,
                 upsert_finding_fn:
                   &AnalyticsOwner.InventoryDefaults.upsert_finding(&1, __MODULE__),
                 publish_event_fn: fn _s, event ->
                   wire = Jason.decode!(Jason.encode!(event))

                   assert wire["log_name"] ==
                            "signals.analytics.inventory.vulnerability_assessment"

                   assert wire["device"]["uid"] == "sr:dev-1"

                   assert_seeded_match(
                     event,
                     "endpoint_inventory_vulnerability",
                     false,
                     "device=sr:dev-1|package.identity_key=pkg-a|cve_id=CVE-2026-0001"
                   )

                   assert wire["unmapped"]["assessment_status"] == "active"
                   assert wire["unmapped"]["assessment"] == "confirmed"
                   assert wire["unmapped"]["signal_type"] == "inventory"
                   assert wire["unmapped"]["event_type"] == "vulnerability_assessment"

                   assert %{
                            "class_uid" => 2002,
                            "category_uid" => 2,
                            "type_uid" => 200_202,
                            "activity_id" => 2,
                            "severity_id" => 1,
                            "time" => time
                          } = wire

                   assert {:ok, _, 0} = DateTime.from_iso8601(time)
                   assert <<_::48, 7::4, _::12, 2::2, _::62>> = Ecto.UUID.dump!(wire["id"])
                   send(parent, :published)
                   :ok
                 end
               )

      assert mailbox() == [
               {:lock, "serviceradar:inventory-vulnerability-lifecycle:CVE-2026-0001"},
               :committed,
               :published
             ]
    end
  end

  defp assert_seeded_match(event, name, recovery, group) do
    seed =
      Enum.find(
        ServiceRadar.Observability.RuleSeeder.default_stateful_rules(),
        &(&1.name == name)
      )

    rule = %{rule_id: name, signal: seed.signal, match: seed.match, group_by: seed.group_by}

    snapshot =
      ServiceRadar.TelemetryWriter.SnapshotPublisher.encode_rule_set_snapshot(%{
        event_rules: [rule]
      })

    assert {:ok, index} = RuleIndexNif.compile_index(snapshot)
    assert {:ok, matches} = RuleIndexNif.match_event(index, Jason.encode!(event))

    assert [%{"rule_id" => ^name, "recovery_match" => ^recovery, "group_key" => ^group}] =
             Jason.decode!(matches)
  end

  def query(_sql, _params), do: {:ok, %{}}

  describe "InventoryAndTelemetryOwners" do
    test "malformed live exposure data fails before a journal can be captured" do
      envelope = %{
        source_subject: "vulnerability.assessment.transitions.3",
        source_stream: "EXPOSURE_TRANSITIONS",
        source_sequence: 12
      }

      payload = %{kind: :EXPOSURE_DELIVERY_KIND_TRANSITIONS, payload_json: "[]"}

      assert {:error, :invalid_exposure_transition} =
               Owners.exposure_delivery(payload, envelope: envelope)

      assert {:error, :invalid_exposure_delivery} = Owners.exposure_delivery(payload)
    end

    test "bgp batches preserve bytes, zero packets, communities, flow_source, and lock order" do
      parent = self()

      later =
        bgp(
          "bgp:b",
          1_700_000_120_000_000_000,
          ~s({"as_path":[64496,64497],"bytes":1500,"packets":0,"bgp_communities":[4259840],"flow_source":"netflow_v9"})
        )

      earlier = bgp("bgp:a", 1_700_000_000_000_000_000, ~s({"as_path":[64496,64497]}))

      assert {:ok, %{keys: ["bgp:a", "bgp:b"]}} =
               Owners.bgp_routing([later, earlier, later],
                 upsert_fn: fn keys, rows -> send(parent, rows) && {:ok, keys} end
               )

      assert_received [first, second]
      assert first.timestamp == ~U[2023-11-14 22:13:00.000000Z]
      assert first.bytes == 0
      assert first.packets == 4
      assert first.bgp_communities == []
      assert second.bytes == 1500
      assert second.packets == 0
      assert second.bgp_communities == [4_259_840]
      assert second.metadata["flow_source"] == "netflow_v9"

      assert {:error, {:invalid_facts_json, "sr:dev-1"}} =
               Owners.device_snmp_fact(%{device_uid: "sr:dev-1"})

      assert {:error, {:missing_oid, "sr:dev-1"}} =
               Owners.device_snmp_fact(%{device_uid: "sr:dev-1", facts_json: "[]"})

      assert {:error, {:invalid_interface_host_observation, "sr:dev-1"}} =
               Owners.interface_host_observation(%{device_uid: "sr:dev-1", host_ip: "192.0.2.10"})

      assert {:error, {:invalid_signal, "bogus"}} =
               Owners.service_catalog(%{signal: "bogus", service_names: ["svc"]})
    end

    test "bgp batches preserve 4-byte ASNs and unsigned 32-bit communities" do
      parent = self()

      high_asn = 4_200_000_001
      high_community = 4_227_072_001

      payload =
        bgp(
          "bgp:high-u32",
          1_700_000_180_000_000_000,
          ~s({"as_path":[64496,#{high_asn}],"bytes":512,"packets":2,"bgp_communities":[#{high_community}]})
        )

      assert {:ok, %{keys: ["bgp:high-u32"]}} =
               Owners.bgp_routing([payload],
                 upsert_fn: fn keys, rows -> send(parent, rows) && {:ok, keys} end
               )

      assert_received [row]
      assert row.as_path == [64_496, high_asn]
      assert row.bgp_communities == [high_community]
    end

    test "trace summary refresh routes to TraceSummaryRefreshHandler" do
      parent = self()
      now_ns = 1_700_000_000_000_000_000

      envelope = %{
        family: 5,
        contract_version: 1,
        idempotency_key: "trace-refresh-1",
        payload: %{
          window_start_ns: now_ns,
          window_end_ns: now_ns + 1_000,
          trace_ids: [],
          reason: "ingest"
        }
      }

      enqueue = fn -> send(parent, :enqueued) && {:ok, :job} end

      assert {:ok, %{family: :trace_summary_refresh, result: %{status: :enqueued}}} =
               Router.route(envelope, handler_opts: [enqueue_fun: enqueue])

      assert_received :enqueued
    end
  end

  defp bgp(key, ns, metadata_json) do
    %{
      observation_key: key,
      router_ip: "192.0.2.1",
      peer_ip: "198.51.100.7",
      prefix: "203.0.113.9",
      origin: "netflow",
      observed_at_ns: ns,
      event_count: 4,
      metadata_json: metadata_json
    }
  end

  defp flush_mailbox, do: mailbox()

  defp mailbox,
    do:
      (receive do
         msg -> [msg | mailbox()]
       after
         0 -> []
       end)
end
