defmodule ServiceRadar.TelemetryWriter.AnalyticsAndInventoryOwnersTest do
  use ExUnit.Case, async: true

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
        tx_fn: tx,
        upsert_episode_fn: decision,
        insert_transition_fn: fn rec, _d ->
          send(parent, {:inserted, rec.transition})
          {:ok, :inserted}
        end,
        publish_transition_fn: fn subj, ev ->
          send(parent, {:published, subj, ev.id})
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
        assert {:ok,
                %{
                  transition: "clear",
                  emitted?: true,
                  transition_inserted?: true,
                  published?: true
                }} =
                 AnalyticsOwner.apply_prediction(%{series_key: "s", transition_kind: kind}, base)

        assert_received {:inserted, "clear"}
        assert_received :tx_committed
        assert_received {:published, "events.analytics.prediction.transition", _}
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

      assert {:ok, %{replayed?: true, published?: true, rate_guard_committed?: false}} =
               AnalyticsOwner.apply_prediction(
                 %{series_key: "s", transition_kind: "open"},
                 replay
               )

      refute_received {:rate_committed, _}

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

      inv = %{entity_key: "sr:dev-1", finding_id: "CVE-2026-0001", observed_at_ns: 1_700_000_000_000_000_000, version_fence: 2}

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
                 acquire_lock_fn: lock,
                 current_fence_fn: fn _ -> {:ok, 3} end,
                 upsert_finding_fn: &AnalyticsOwner.InventoryDefaults.upsert_finding(&1, __MODULE__),
                 publish_event_fn: fn _s, event ->
                   wire = Jason.decode!(Jason.encode!(event))
                   assert %{"class_uid" => 2002, "category_uid" => 2, "type_uid" => 200_202,
                            "activity_id" => 2, "severity_id" => 1, "time" => time} = wire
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

  def query(_sql, _params), do: {:ok, %{}}

  describe "InventoryAndTelemetryOwners" do
    test "malformed live exposure data fails before a journal can be captured" do
      envelope = %{
        source_subject: "vulnerability.assessment.transitions.3",
        source_stream: "EXPOSURE_TRANSITIONS",
        source_sequence: 12
      }

      payload = %{kind: :EXPOSURE_DELIVERY_KIND_TRANSITIONS, payload_json: "[]"}
      assert {:error, :invalid_exposure_transition} = Owners.exposure_delivery(payload, envelope: envelope)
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
               Owners.bgp_routing([later, earlier],
                 upsert_fn: fn keys, rows -> send(parent, rows) && {:ok, keys} end
               )

      assert_received [first, second]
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
