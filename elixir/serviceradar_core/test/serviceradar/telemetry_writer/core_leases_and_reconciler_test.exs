defmodule ServiceRadar.TelemetryWriter.CoreLeasesAndReconcilerTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.TelemetryWriter.StateConsumer
  alias ServiceRadar.TelemetryWriter.StateOwners.BlockLease
  alias ServiceRadar.TelemetryWriter.StateOwners.LeaseManager
  alias ServiceRadar.TelemetryWriter.StateStreamReconciler
  alias ServiceRadar.TelemetryWriter.StateStreamSpec

  describe "LeaseManager and BlockLease" do
    test "enforces conditional KV ownership across replicas, monotonic tokens, and rejects nil lease" do
      assert {:error, :no_active_lease} =
               BlockLease.verify(
                 %{family: :trivy_report, block: 1, fencing_token: 1, holder_id: "core-a"},
                 current_lease: nil
               )

      lease = %{family: :trivy_report, block: 1, fencing_token: 7, holder_id: "core-a"}
      assert {:ok, ^lease} = BlockLease.verify(lease, current_lease: lease)
      assert {:error, {:stale_fencing_token, _}} =
               BlockLease.verify(%{lease | fencing_token: 8}, current_lease: lease)
      assert {:error, {:lease_holder_mismatch, _}} =
               BlockLease.verify(lease, current_lease: Map.delete(lease, :holder_id))

      kv = start_conditional_kv()
      kv_opts = kv_callbacks(kv)

      a =
        start_supervised!({LeaseManager, [name: :lease_a, table: :lease_tbl_a] ++ kv_opts},
          id: :lease_a
        )

      b =
        start_supervised!({LeaseManager, [name: :lease_b, table: :lease_tbl_b] ++ kv_opts},
          id: :lease_b
        )

      offline =
        start_supervised!(
          {LeaseManager,
           name: :lease_offline, table: :lease_tbl_off, connect_fun: fn -> {:error, :down} end},
          id: :lease_offline
        )

      assert {:error, :kv_unavailable} =
               LeaseManager.acquire(:trivy_report, 7, server: offline, holder_id: "core-x")

      assert {:ok, %{fencing_token: t1, revision: r1}} =
               LeaseManager.acquire(:trivy_report, 7, server: a, holder_id: "core-a")

      assert {:error, {:lease_held, %{holder_id: "core-a", fencing_token: ^t1}}} =
               LeaseManager.acquire(:trivy_report, 7, server: b, holder_id: "core-b")

      assert {:ok, %{revision: ^r1}} =
               LeaseManager.acquire(:trivy_report, 7, server: a, holder_id: "core-a")

      assert :ok = LeaseManager.release(:trivy_report, 7, server: a, holder_id: "core-a")

      assert {:ok, %{fencing_token: t2, revision: r2}} =
               LeaseManager.acquire(:trivy_report, 7, server: b, holder_id: "core-b")

      assert t2 > t1 and r2 > r1
      assert LeaseManager.verify_current(:trivy_report, 7, server: a).holder_id == "core-b"
    end
  end

  describe "StateConsumer" do
    test "a productive durable is polled again before the idle interval" do
      parent = self()
      ref = make_ref()
      state = %StateConsumer{
        polling: %{ref => %{durable_name: "busy"}},
        connect_fun: fn -> send(parent, :polled); {:error, :offline} end,
        retry_ms: 0,
        pull_interval_ms: 500
      }

      assert {:noreply, %{acked: 64}} = StateConsumer.handle_info({ref, {64, 0}}, state)
      assert_receive :polled, 250
    end

    test "defaults to all shared and leased durables and redelivers only on exact -NAK" do
      pid =
        start_supervised!(
          {StateConsumer, name: :state_consumer_all_durables, poll_on_boot: false},
          id: :state_consumer_all_durables
        )

      durables = StateConsumer.durables(pid)
      assert length(durables) == length(StateStreamSpec.all_durable_specs())
      assert Enum.any?(durables, &(&1.mode == :leased_block and &1.family == "trivy_report"))

      {:ok, broker} = Agent.start_link(fn -> %{pending: [%{seq: 1, body: "msg"}], acks: []} end)
      parent = self()

      ack_fun = fn signal ->
        Agent.update(broker, fn st ->
          %{
            st
            | pending: if(signal == "+ACK", do: [], else: st.pending),
              acks: st.acks ++ [signal]
          }
        end)

        send(parent, {:broker_signal, signal})
      end

      assert {:error, :db_down} =
               StateConsumer.handle_delivery(%{body: "msg"}, ack_fun,
                 route_fun: fn _, _ -> {:error, :db_down} end
               )

      assert_received {:broker_signal, "-NAK"}
      assert [%{seq: 1, body: "msg"}] = Agent.get(broker, & &1.pending)

      assert {:ok, %{status: :applied}} =
               StateConsumer.handle_delivery(%{body: "msg"}, ack_fun,
                 route_fun: fn _, _ -> {:ok, %{status: :applied}} end
               )

      assert_received {:broker_signal, "+ACK"}
      assert [] = Agent.get(broker, & &1.pending)
    end
  end

  describe "StateStreamReconciler" do
    test "settings read errors leave configured streams and durables untouched" do
      request = fn _, _ -> flunk("unexpected JetStream request") end
      assert {:error, :repo_unavailable} =
               StateStreamReconciler.reconcile_settings(request, {:error, :repo_unavailable}, [])
    end

    test "passive replicas skip boot, periodic and manual topology requests" do
      refute ServiceRadar.Cluster.ClusterStatus.coordinator?()
      pid = start_supervised!({StateStreamReconciler,
        name: :passive_writer_reconciler, interval_ms: 0, initial_delay_ms: 0,
        connect_fun: fn -> flunk("passive replica connected") end})
      send(pid, :reconcile)
      assert :ok = StateStreamReconciler.reconcile(pid)
    end


    test "uses active profile, provisions SNMP_TRAPS per-block durables, and updates max_bytes" do
      events = %{"config" => %{"name" => "events", "subjects" => ["events.>"]}}
      streams = start_supervised!({Agent, fn ->
        %{streams: %{"events" => events}, durables: %{}, updates: []}
      end})

      request = fn subject, body ->
        case subject do
          "$JS.API.STREAM.INFO." <> name ->
            {:ok,
             Jason.encode!(
               Agent.get(streams, &Map.get(&1.streams, name)) || %{"error" => %{"code" => 404}}
             )}

          "$JS.API.STREAM.CREATE." <> name ->
            entry = %{"config" => Jason.decode!(body), "state" => %{"bytes" => 0}}
            Agent.update(streams, &put_in(&1, [:streams, name], entry))
            {:ok, Jason.encode!(entry)}

          "$JS.API.STREAM.UPDATE." <> name ->
            cfg = Jason.decode!(body)

            Agent.update(streams, fn st ->
              st |> put_in([:streams, name, "config"], cfg) |> update_in([:updates], &[name | &1])
            end)

            {:ok, Jason.encode!(%{"config" => cfg})}

          "$JS.API.CONSUMER.DURABLE.CREATE." <> rest ->
            cfg = Jason.decode!(body)["config"]
            Agent.update(streams, &put_in(&1, [:durables, rest], cfg))
            {:ok, Jason.encode!(%{"name" => cfg["durable_name"]})}
        end
      end

      assert :ok = StateStreamReconciler.reconcile_with(request, profile: :compact)
      st = Agent.get(streams, & &1)
      health = st.streams["TELEMETRY_WRITER_HEALTH"]["config"]
      assert health["subjects"] == ["serviceradar.telemetry_writer.health.>"]
      assert health["max_bytes"] > 0 and health["max_age"] > 0
      assert health["max_msgs_per_subject"] == 1
      consumer = st.durables["TELEMETRY_WRITER_HEALTH.writer-health"]
      assert consumer["deliver_subject"] == "serviceradar.telemetry_writer.heartbeat_delivery"
      assert consumer["deliver_policy"] == "last_per_subject"
      assert consumer["ack_policy"] == "none"
      assert st.streams["STATE_V1"]["config"]["num_replicas"] == 1
      assert st.streams["TELEMETRY_DLQ_V1"]["config"]["num_replicas"] == 1
      assert st.streams["SNMP_TRAPS"]["config"]["num_replicas"] == 1
      for bucket <- ~w(telemetry_block_leases SERVICERADAR_WRITER_LEASES) do
        config = st.streams["KV_#{bucket}"]["config"]
        assert config["subjects"] == ["$KV.#{bucket}.>"]
        assert config["max_msgs_per_subject"] == 1
        assert config["max_bytes"] == 4_194_304
        if bucket == "telemetry_block_leases", do: assert(config["max_age"] == 60_000_000_000)
      end

      for {stream, family, subject} <- [
            {"events", "logs", "logs.>"},
            {"events", "events", "events.>"},
            {"events", "bmp-causal", "bmp.events.>"},
            {"events", "siem-causal", "siem.events.>"},
            {"metrics", "metrics", "metrics.>"},
            {"analytics_predictions", "analytics-inventory", "signals.analytics.inventory.>"},
            {"analytics_predictions", "analytics-predictions", "signals.analytics.predictions.>"},
            {"trivy_reports", "trivy", "trivy.report.>"},
            {"ARANCINI_CAUSAL", "arancini-causal", "arancini.updates.>"},
            {"ARANCINI_CAUSAL", "arancini-peers", "arancini.peers.>"}
          ] do
        key = "#{stream}.serviceradar-event-writer-#{family}-b000"
        assert st.durables[key]["max_ack_pending"] == 1_024
        filters = st.durables[key]["filter_subjects"]
        prefix = String.trim_trailing(subject, ".>")
        if family in ["metrics", "events"] do
          subjects = if family == "events", do: ~w(events.vantage.pos.sale events.vantage.pos.refund), else: ~w(metrics.timeseries.webrtc.relay.status metrics.icmp.ping.latency
                            metrics.rperf.tcp.rate metrics.mtr.hop.loss metrics.sweep.host.up
                            metrics.sysmon.network.bytes_recv metrics.snmp.interface.bytes
                            metrics.event_writer.ingestion.lanes metrics.telemetry.writer)
          for subject <- subjects do
            tokens = String.split(subject, ".")
            assert Enum.count(filters, fn filter ->
              parts = String.split(filter, ".")
              length(tokens) >= length(parts) and
                (List.last(parts) == ">" or length(parts) == length(tokens)) and
                Enum.all?(Enum.zip(parts, tokens), fn {a, z} -> a in ["*", ">", z] end)
            end) == 1
          end
        end

        assert "#{prefix}.*" in filters
        refute subject in filters
        refute Enum.any?(filters, &String.starts_with?(&1, "#{prefix}.v1.b017."))
      end

      assert st.durables["events.serviceradar-event-writer-logs-b017"]["filter_subject"] ==
               "logs.v1.b017.>"

      assert st.streams["SNMP_TRAPS"]["config"]["retention"] == "workqueue"

      assert st.durables["SNMP_TRAPS.serviceradar-event-writer-snmp-traps-b000"]["filter_subject"] ==
               "traps.snmp.v1.*.b000"

      assert st.durables["SNMP_TRAPS.serviceradar-event-writer-snmp-traps-b127"]["max_deliver"] ==
               -1

      assert :ok =
               StateStreamReconciler.reconcile_with(request,
                 profile: :compact,
                 max_bytes: 512_000_000
               )

      assert Agent.get(streams, & &1.streams["STATE_V1"]["config"]["max_bytes"]) == 512_000_000
      assert "STATE_V1" in Agent.get(streams, & &1.updates)
    end
  end

  defp start_conditional_kv do
    start_supervised!({Agent, fn -> %{seq: 0, entries: %{}} end}, id: make_ref())
  end

  defp kv_callbacks(kv) do
    [
      kv_get: fn bucket, key ->
        Agent.get(kv, fn st ->
          case Map.get(st.entries, {bucket, key}) do
            nil -> {:ok, :not_found}
            {:deleted, seq} -> {:ok, {:deleted, seq}}
            {:ok, seq, entry} -> {:ok, {:ok, seq, entry}}
          end
        end)
      end,
      kv_put_cas: fn bucket, key, payload, expected ->
        Agent.get_and_update(kv, fn st ->
          current_seq =
            case Map.get(st.entries, {bucket, key}) do
              nil -> 0
              {:deleted, seq} -> seq
              {:ok, seq, _} -> seq
            end

          if current_seq == expected do
            next_seq = st.seq + 1
            entry = {:ok, next_seq, Jason.decode!(payload)}

            {{:ok, next_seq},
             %{seq: next_seq, entries: Map.put(st.entries, {bucket, key}, entry)}}
          else
            {{:error, :conflict}, st}
          end
        end)
      end,
      kv_delete_cas: fn bucket, key, expected ->
        Agent.get_and_update(kv, fn st ->
          case Map.get(st.entries, {bucket, key}) do
            {:ok, ^expected, _} ->
              next_seq = st.seq + 1
              entries = Map.put(st.entries, {bucket, key}, {:deleted, next_seq})
              {{:ok, next_seq}, %{seq: next_seq, entries: entries}}

            _ ->
              {{:error, :conflict}, st}
          end
        end)
      end
    ]
  end
end
