defmodule ServiceRadar.TelemetryWriter.CoreLeasesAndReconcilerTest do
  use ExUnit.Case, async: false

  alias ServiceRadar.EventWriter.ConsumerReconciler
  alias ServiceRadar.TelemetryWriter.OtlpLogSubjects
  alias ServiceRadar.TelemetryWriter.StateConsumer
  alias ServiceRadar.TelemetryWriter.StateOwners.BlockLease
  alias ServiceRadar.TelemetryWriter.StateOwners.LeaseManager
  alias ServiceRadar.TelemetryWriter.StateStreamReconciler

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
        connect_fun: fn ->
          send(parent, :polled)
          {:error, :offline}
        end,
        retry_ms: 0,
        pull_interval_ms: 500
      }

      assert {:noreply, %{acked: 64}} = StateConsumer.handle_info({ref, {64, 0}}, state)
      assert_receive :polled, 250
    end

    test "failed ordinary and edge batches wait for the polling interval" do
      for family <- ["service_catalog", "edge_record_ledger"] do
        ref = make_ref()
        spec = %{family: family, durable_name: family}
        state = %StateConsumer{polling: %{ref => spec}, pull_interval_ms: 50}

        assert {:noreply, %{acked: 0, nacked: 8, polling: polling}} =
                 StateConsumer.handle_info({ref, {0, 8}}, state)

        assert polling == %{}
        assert_receive {:ready, ^spec}, 500
      end
    end

    test "failed ACK publication does not count as progress" do
      assert {:error, :offline} =
               StateConsumer.handle_delivery(
                 %{body: "example"},
                 fn "+ACK" -> {:error, :offline} end,
                 route_fun: fn _, _ -> {:ok, %{}} end
               )
    end

    test "defaults to all shared and leased durables and redelivers only on exact -NAK" do
      pid =
        start_supervised!(
          {StateConsumer, name: :state_consumer_all_durables, poll_on_boot: false},
          id: :state_consumer_all_durables
        )

      durables = StateConsumer.durables(pid)

      shared =
        ~w(service_catalog promotion_alert device_snmp_fact interface_host_observation
                  trace_summary_refresh netflow_interface_cache bgp_routing_observation
                  mtr_path_observation adhoc_scan_result exposure_delivery k8s_node_snapshot edge_record_ledger)

      leased = ~w(trivy_report k8s_public_endpoints bmp_router_state bmp_peer_session
                  analytics_prediction analytics_inventory)

      shared_routes =
        for family <- shared do
          {:shared, family, nil, "state-v1-#{family}", "state.v1.#{family}.>"}
        end

      leased_routes =
        for family <- leased do
          {:leased_block, family, 0, "state-v1-#{family}", "state.v1.#{family}.>"}
        end

      assert length(durables) == 18
      assert MapSet.size(MapSet.new(durables, & &1.durable_name)) == 18

      routes =
        MapSet.new(durables, fn spec ->
          assert spec.stream == "STATE_V1"
          {spec.mode, spec.family, spec[:block], spec.durable_name, spec.filter_subject}
        end)

      assert routes == MapSet.new(shared_routes ++ leased_routes)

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

    test "bounds concurrent pull tasks and releases slots when a poll task exits abnormally" do
      parent = self()
      specs = for i <- 1..6, do: %{durable_name: "durable-#{i}", mode: :shared}

      state = %StateConsumer{
        durables: specs,
        max_concurrency: 2,
        retry_ms: 20,
        connect_fun: fn ->
          send(parent, {:started, self()})

          receive do
            :stop -> :offline
          end
        end
      }

      assert {:noreply, after_poll} = StateConsumer.handle_info(:poll, state)
      assert map_size(after_poll.polling) == 2
      assert_receive {:started, pid1}, 250
      assert_receive {:started, pid2}, 250
      refute_receive {:started, _}, 50

      [{ref1, crashed_spec} | _] = Map.to_list(after_poll.polling)

      assert {:noreply, recovered} =
               StateConsumer.handle_info({:DOWN, ref1, :process, pid1, :killed}, after_poll)

      assert map_size(recovered.polling) == 2
      refute Map.has_key?(recovered.polling, ref1)
      assert_receive {:started, pid3}, 250
      assert_receive {:ready, ^crashed_spec}, 250

      for pid <- [pid1, pid2, pid3], do: send(pid, :stop)
    end

    test "prioritizes shared durables ahead of leased blocks and backs off empty leased polls" do
      parent = self()

      leased =
        for i <- 0..3 do
          %{durable_name: "leased-#{i}", mode: :leased_block, family: "trivy_report", block: i}
        end

      shared = %{
        durable_name: "state-v1-edge_record_ledger",
        mode: :shared,
        family: "edge_record_ledger",
        block: nil
      }

      state = %StateConsumer{
        durables: leased ++ [shared],
        max_concurrency: 1,
        retry_ms: 20,
        pull_interval_ms: 40,
        max_idle_interval_ms: 200,
        lease_held_backoff_ms: 120,
        connect_fun: fn ->
          send(parent, :connected)
          {:error, :offline}
        end
      }

      assert {:noreply, after_poll} = StateConsumer.handle_info(:poll, state)
      assert [%{durable_name: "state-v1-edge_record_ledger"}] = Map.values(after_poll.polling)
      assert_receive :connected, 250

      leased_spec = hd(leased)
      ref = make_ref()

      idle_state = %StateConsumer{
        polling: %{ref => leased_spec},
        pull_interval_ms: 30,
        max_idle_interval_ms: 200,
        lease_held_backoff_ms: 120
      }

      assert {:noreply, %{idle_streaks: %{"leased-0" => 1}}} =
               StateConsumer.handle_info({ref, {0, 0}}, idle_state)

      assert_receive {:ready, ^leased_spec}, 250

      ref2 = make_ref()

      held_state = %StateConsumer{
        polling: %{ref2 => leased_spec},
        lease_held_backoff_ms: 40
      }

      assert {:noreply, %{polling: polling}} =
               StateConsumer.handle_info({ref2, :lease_held}, held_state)

      assert polling == %{}
      assert_receive {:ready, ^leased_spec}, 250
    end

    test "pull request payload uses no_wait without expires and routes real JetStream messages by sid" do
      decoded = Jason.decode!(StateConsumer.pull_request_payload(64))
      assert decoded == %{"batch" => 64, "no_wait" => true}
      refute Map.has_key?(decoded, "expires")

      fake_gnat = start_fake_gnat(self())
      task_a = spawn(fn -> receive do: (:stop -> :ok) end)
      task_b = spawn(fn -> receive do: (:stop -> :ok) end)
      on_exit(fn -> for p <- [task_a, task_b], Process.alive?(p), do: send(p, :stop) end)

      state = %StateConsumer{
        inbox_prefix: "_INBOX.state_v1.test",
        max_concurrency: 2
      }

      # Concurrent pulls check out two distinct persistent slot subscriptions.
      assert {:reply, {:ok, inbox0, sid0}, state} =
               StateConsumer.handle_call({:register_pull, fake_gnat, task_a}, self(), state)

      assert {:reply, {:ok, inbox1, sid1}, state} =
               StateConsumer.handle_call({:register_pull, fake_gnat, task_b}, self(), state)

      assert inbox0 == "_INBOX.state_v1.test.slot.0"
      assert inbox1 == "_INBOX.state_v1.test.slot.1"
      assert sid0 != sid1
      assert_received {:gnat_sub, ^inbox0, ^sid0}
      assert_received {:gnat_sub, ^inbox1, ^sid1}

      # Pool is capped at max_concurrency.
      assert {:reply, {:error, :no_free_slot}, ^state} =
               StateConsumer.handle_call({:register_pull, fake_gnat, self()}, self(), state)

      # Real JetStream wire format: data message topic is the stream subject, NOT the inbox.
      data_msg = %{
        gnat: fake_gnat,
        sid: sid0,
        topic: "state.v1.edge_record_ledger.b000",
        reply_to: "$JS.ACK.STATE_V1.state-v1-edge_record_ledger.1",
        body: "payload-0"
      }

      status_msg = %{
        gnat: fake_gnat,
        sid: sid1,
        topic: inbox1,
        reply_to: nil,
        body: ""
      }

      parent = self()
      # Verify both messages route to the right owner pid by sid.
      state_self =
        then(state, fn st ->
          {:noreply, st} =
            StateConsumer.handle_cast({:unregister_pull, fake_gnat, sid0, task_a}, st)

          {:noreply, st} =
            StateConsumer.handle_cast({:unregister_pull, fake_gnat, sid1, task_b}, st)

          st
        end)

      # Reusing slots emits zero additional Gnat.sub or Gnat.unsub calls.
      assert {:reply, {:ok, ^inbox1, ^sid1}, state_self} =
               StateConsumer.handle_call({:register_pull, fake_gnat, parent}, self(), state_self)

      assert {:reply, {:ok, ^inbox0, ^sid0}, state_self} =
               StateConsumer.handle_call({:register_pull, fake_gnat, task_b}, self(), state_self)

      refute_received {:gnat_sub, _, _}
      refute_received {:gnat_unsub, _}

      routed_data = %{data_msg | sid: sid1, body: "payload-1"}
      assert {:noreply, ^state_self} = StateConsumer.handle_info({:msg, routed_data}, state_self)
      assert_received {:msg, ^routed_data}

      routed_status = %{status_msg | sid: sid1}

      assert {:noreply, ^state_self} =
               StateConsumer.handle_info({:msg, routed_status}, state_self)

      assert_received {:msg, ^routed_status}

      # Missing sid never crashes the GenServer.
      assert {:noreply, ^state_self} =
               StateConsumer.handle_info({:msg, %{topic: inbox1, body: "no-sid"}}, state_self)

      # Dead task releases its slot back to the pool so slots never leak.
      dead_ref = make_ref()

      dead_state = %{
        state_self
        | polling: %{dead_ref => %{durable_name: "d1", mode: :shared}},
          connect_fun: fn -> {:error, :offline} end,
          retry_ms: 500
      }

      assert {:noreply, recovered} =
               StateConsumer.handle_info({:DOWN, dead_ref, :process, task_b, :killed}, dead_state)

      refute Map.has_key?(recovered.inflight_by_sid, sid0)
      assert [{0, ^inbox0, ^sid0}] = recovered.conn_pools[fake_gnat].free

      # Dead connection cleans up only its own pool and sids, preserving another conn's same sid.
      other_conn = :other_conn
      mon_ref = make_ref()

      multi_state = %{
        recovered
        | conn_monitors: %{mon_ref => fake_gnat},
          conn_pools:
            Map.put(recovered.conn_pools, other_conn, %{
              next_slot: 1,
              free: [],
              in_use: %{sid1 => {0, "_INBOX.other.slot.0", sid1, task_a}}
            })
      }

      assert {:noreply, after_down} =
               StateConsumer.handle_info(
                 {:DOWN, mon_ref, :process, fake_gnat, :noproc},
                 multi_state
               )

      refute Map.has_key?(after_down.conn_pools, fake_gnat)
      assert after_down.conn_monitors == %{}
      assert Map.get(after_down.inflight_by_sid, sid1) == task_a

      # Stale message from the dead connection is NOT routed to other_conn's task with same sid.
      stale_msg = %{
        gnat: fake_gnat,
        sid: sid1,
        topic: "state.v1.device_snmp_fact.b115",
        reply_to: "$JS.ACK.STATE_V1.stale.1",
        body: "stale"
      }

      assert {:noreply, ^after_down} = StateConsumer.handle_info({:msg, stale_msg}, after_down)
      refute_received {:msg, ^stale_msg}

      # terminate/2 unsubscribes every persistent slot.
      assert :ok = StateConsumer.terminate(:normal, recovered)
      assert_received {:gnat_unsub, ^sid0}
      assert_received {:gnat_unsub, ^sid1}
    end

    test "end-to-end pull routes stream-subject JetStream delivery and reuses persistent slot" do
      parent = self()

      handler = fn conn, subject, _payload, opts, sub_map ->
        if String.starts_with?(subject, "$JS.API.CONSUMER.MSG.NEXT.") do
          inbox = Keyword.fetch!(opts, :reply_to)
          {subscriber, sid} = Map.fetch!(sub_map, inbox)
          send(parent, {:pull_requested, subject, inbox, sid})

          # Deliver real JetStream data frame (topic != inbox) followed by 404 status frame.
          send(
            subscriber,
            {:msg,
             %{
               gnat: conn,
               sid: sid,
               topic: "state.v1.device_snmp_fact.b115",
               reply_to: "$JS.ACK.STATE_V1.state-v1-device_snmp_fact.1",
               body: "real-msg"
             }}
          )

          send(subscriber, {:msg, %{gnat: conn, sid: sid, topic: inbox, reply_to: nil, body: ""}})
        end
      end

      fake_gnat = start_fake_gnat(parent, handler)

      consumer =
        start_supervised!(
          {StateConsumer,
           name: :state_consumer_sid_e2e,
           poll_on_boot: false,
           max_concurrency: 1,
           inbox_prefix: "_INBOX.state_v1.e2e",
           pull_interval_ms: 5_000,
           connect_fun: fn -> {:ok, fake_gnat} end,
           durables: [%{durable_name: "state-v1-device_snmp_fact", mode: :shared}],
           route_fun: fn body, _opts ->
             send(parent, {:routed, body})
             {:ok, %{status: :applied}}
           end},
          id: :state_consumer_sid_e2e
        )

      send(consumer, :poll)
      assert_receive {:gnat_sub, "_INBOX.state_v1.e2e.slot.0", sid}, 500
      assert_receive {:pull_requested, _, "_INBOX.state_v1.e2e.slot.0", ^sid}, 500
      assert_receive {:routed, "real-msg"}, 500
      assert_receive {:gnat_pub, "$JS.ACK.STATE_V1.state-v1-device_snmp_fact.1", "+ACK"}, 500

      # A second poll reuses the same slot with zero extra Gnat.sub/Gnat.unsub calls.
      assert_receive {:pull_requested, _, "_INBOX.state_v1.e2e.slot.0", ^sid}, 500
      assert_receive {:routed, "real-msg"}, 500
      refute_receive {:gnat_sub, _, _}, 50
      refute_receive {:gnat_unsub, _}, 50
    end
  end

  test "shared source broker payload starts unlimited retries at the stream ack wait" do
    config = ConsumerReconciler.default_config()
    stream = Map.put(hd(config.streams), :consumer_ack_wait_ns, 8_000_000_000)
    opts = ConsumerReconciler.ensure_opts(config, stream)

    payload =
      ServiceRadar.NATS.JetstreamConsumer.consumer_payload(
        opts[:stream_name],
        opts[:consumer_name],
        opts[:filter_subject],
        opts
      )

    assert payload.config.max_deliver == -1
    assert payload.config.ack_wait == 8_000_000_000

    assert payload.config.backoff ==
             [8_000_000_000, 15_000_000_000, 30_000_000_000, 60_000_000_000, 300_000_000_000]
  end

  describe "StateStreamReconciler" do
    test "settings read errors leave configured streams and durables untouched" do
      request = fn _, _ -> flunk("unexpected JetStream request") end

      assert {:error, :repo_unavailable} =
               StateStreamReconciler.reconcile_settings(request, {:error, :repo_unavailable}, [])
    end

    test "passive replicas skip boot, periodic and manual topology requests" do
      refute ServiceRadar.Cluster.ClusterStatus.coordinator?()

      pid =
        start_supervised!(
          {StateStreamReconciler,
           name: :passive_writer_reconciler,
           interval_ms: 0,
           initial_delay_ms: 0,
           connect_fun: fn -> flunk("passive replica connected") end}
        )

      send(pid, :reconcile)
      assert :ok = StateStreamReconciler.reconcile(pid)
    end

    test "uses active profile, collapses ordered durables with legacy pruning, and updates max_bytes" do
      existing =
        Map.new(ServiceRadar.EventWriter.Config.load().streams, fn source ->
          {source.stream_name,
           %{"config" => %{"name" => source.stream_name, "subjects" => [source.subject]}}}
        end)

      legacy_durables = %{
        "STATE_V1.state-v1-trivy_report-b000" => %{
          "filter_subject" => "state.v1.trivy_report.b000"
        },
        "STATE_V1.state-v1-trivy_report-b127" => %{
          "filter_subject" => "state.v1.trivy_report.b127"
        },
        "SNMP_TRAPS.serviceradar-event-writer-snmp-traps-b042" => %{
          "filter_subject" => "traps.snmp.v1.*.b042"
        },
        "events.serviceradar-event-writer-logs" => %{"filter_subject" => "logs.>"},
        "events.serviceradar-event-writer-logs-b016" => %{"filter_subject" => "logs.v1.b016.>"},
        "events.serviceradar-event-writer-logs-b127" => %{"filter_subject" => "logs.v1.b127.>"},
        "events.serviceradar-event-writer-falco-b007" => %{
          "filter_subject" => "falco.logs.v1.b007.>"
        },
        "metrics.serviceradar-event-writer-metrics" => %{"filter_subject" => "metrics.>"},
        "metrics.serviceradar-event-writer-metrics-b099" => %{
          "filter_subject" => "metrics.v1.b099.>"
        }
      }

      streams =
        start_supervised!(
          {Agent,
           fn ->
             %{streams: existing, durables: legacy_durables, updates: [], events: []}
           end}
        )

      request = fn subject, body ->
        case subject do
          "$JS.API.STREAM.INFO.events" when body != "" ->
            {:error, :subject_history_unavailable}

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

          "$JS.API.STREAM.MSG.GET.KV_serviceradar_cutover" ->
            case Agent.get(streams, & &1[:cutover_value]) do
              nil -> {:ok, Jason.encode!(%{"error" => %{"code" => 404, "err_code" => 10_037}})}
              val -> {:ok, Jason.encode!(%{"message" => %{"data" => Base.encode64(val)}})}
            end

          "$KV.serviceradar_cutover.scale-alert-evaluation-pipeline" ->
            Agent.update(streams, &Map.put(&1, :cutover_value, body))
            {:ok, Jason.encode!(%{"stream" => "KV_serviceradar_cutover", "seq" => 1})}

          "$JS.API.CONSUMER.NAMES." <> stream ->
            prefix = stream <> "."

            names =
              streams
              |> Agent.get(fn st ->
                for {key, _} <- st.durables,
                    String.starts_with?(key, prefix),
                    do: String.replace_prefix(key, prefix, "")
              end)
              |> Enum.sort()

            {:ok, Jason.encode!(%{"consumers" => names, "total" => length(names), "offset" => 0})}

          "$JS.API.CONSUMER.DELETE." <> rest ->
            Agent.update(streams, fn st ->
              st
              |> update_in([:durables], &Map.delete(&1, rest))
              |> update_in([:events], &[{:delete, rest} | &1])
            end)

            {:ok, Jason.encode!(%{"success" => true})}

          "$JS.API.CONSUMER.INFO." <> rest ->
            case Agent.get(streams, & &1.durables[rest]) do
              nil -> {:ok, Jason.encode!(%{error: %{code: 404}})}
              cfg -> {:ok, Jason.encode!(%{config: cfg})}
            end

          "$JS.API.CONSUMER.DURABLE.CREATE." <> rest ->
            cfg = Jason.decode!(body)["config"]

            Agent.update(streams, fn st ->
              st
              |> put_in([:durables, rest], cfg)
              |> update_in([:events], &[{:create, rest} | &1])
            end)

            {:ok, Jason.encode!(%{"name" => cfg["durable_name"]})}
        end
      end

      for {key, value} <- [
            {"OTEL_LOGS_SUBJECT", "logs.deployed.custom.example"},
            {"AGENT_GATEWAY_OTLP_RELAY_LOGS_SUBJECT", "logs.custom.region.example"}
          ] do
        previous = System.get_env(key)
        System.put_env(key, value)

        on_exit(fn ->
          if previous, do: System.put_env(key, previous), else: System.delete_env(key)
        end)
      end

      query = fn _, [] ->
        {:ok,
         %{
           rows: [
             ["invalid.example", "otel.metrics.raw"],
             ["rum.beacons", nil],
             ["invalid.example", "events.analytics.inventory.lifecycle"],
             ["invalid.example", "events.v1.b017.flow.attribution"],
             ["invalid.example", "logs.*"],
             ["metrics.custom", nil],
             ["invalid.example", "metrics.custom"],
             ["events.otlp", "logs.collector.only.example"],
             ["edge.example", "collectorlogs"],
             ["events.custom", "logs.otel"],
             ["events.custom", "logs.v1.b127.example"],
             ["invalid.example", "logs.v1.b128.example"]
           ]
         }}
      end

      assert {:error, :offline} =
               OtlpLogSubjects.load(fn _, [] -> {:error, :offline} end)

      assert {:ok, subjects} = OtlpLogSubjects.load(query)

      assert :ok =
               StateStreamReconciler.reconcile_with(request,
                 profile: :compact,
                 otlp_subjects: subjects,
                 cutover_ready?: fn -> true end
               )

      snapshot =
        ServiceRadar.TelemetryWriter.Settings.defaults()
        |> ServiceRadar.TelemetryWriter.SnapshotPublisher.encode_settings_snapshot(subjects)
        |> Jason.decode!()

      assert snapshot["otlp_prefixes"] == ["events.otlp", "edge.example", "events.custom"]
      assert "collectorlogs" in snapshot["otlp_log_subjects"]
      assert "logs.v1.b127.example" in snapshot["otlp_log_subjects"]
      refute "logs.v1.b128.example" in snapshot["otlp_log_subjects"]
      refute "otel.metrics.raw" in snapshot["otlp_log_subjects"]
      refute "metrics.custom" in snapshot["otlp_log_subjects"]
      refute "logs.*" in snapshot["otlp_log_subjects"]
      refute "events.analytics.inventory.lifecycle" in snapshot["otlp_log_subjects"]
      refute "events.v1.b017.flow.attribution" in snapshot["otlp_log_subjects"]
      assert "logs.collector.only.example" in snapshot["otlp_log_subjects"]
      assert "logs.deployed.custom.example" in snapshot["otlp_log_subjects"]
      assert "logs.custom.region.example" in snapshot["otlp_log_subjects"]
      st = Agent.get(streams, & &1)
      events = Enum.reverse(st.events)

      # Verify WorkQueue migration deletes legacy -bNNN BEFORE creating single family consumer.
      del_trivy =
        Enum.find_index(events, &(&1 == {:delete, "STATE_V1.state-v1-trivy_report-b000"}))

      create_trivy = Enum.find_index(events, &(&1 == {:create, "STATE_V1.state-v1-trivy_report"}))
      assert is_integer(del_trivy) and is_integer(create_trivy) and del_trivy < create_trivy

      del_snmp =
        Enum.find_index(
          events,
          &(&1 == {:delete, "SNMP_TRAPS.serviceradar-event-writer-snmp-traps-b042"})
        )

      create_snmp =
        Enum.find_index(
          events,
          &(&1 == {:create, "SNMP_TRAPS.serviceradar-event-writer-snmp-traps"})
        )

      assert is_integer(del_snmp) and is_integer(create_snmp) and del_snmp < create_snmp

      # Verify source-stream unsharded legacy durable is deleted AFTER shard b000 is created.
      create_logs0 =
        Enum.find_index(events, &(&1 == {:create, "events.serviceradar-event-writer-logs-b000"}))

      del_logs =
        Enum.find_index(events, &(&1 == {:delete, "events.serviceradar-event-writer-logs"}))

      assert is_integer(create_logs0) and is_integer(del_logs) and create_logs0 < del_logs

      for obsolete <- Map.keys(legacy_durables) do
        refute Map.has_key?(st.durables, obsolete),
               "expected obsolete consumer #{obsolete} deleted"
      end

      for key <- [
            "events.serviceradar-event-writer-logs-b000",
            "SNMP_TRAPS.serviceradar-event-writer-snmp-traps"
          ] do
        durable = Map.fetch!(st.durables, key)
        assert durable["max_deliver"] == -1
        assert durable["ack_wait"] == 15_000_000_000

        assert durable["backoff"] ==
                 [15_000_000_000, 15_000_000_000, 30_000_000_000, 60_000_000_000, 300_000_000_000]
      end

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

      assert st.streams["ALERT_CANDIDATES_V1_S0"]["config"]["subjects"] == [
               "alerts.candidates.v1.>"
             ]

      assert st.streams["ALERT_CANDIDATES_V1_S0"]["config"]["num_replicas"] == 1
      assert st.streams["SNMP_TRAPS"]["config"]["num_replicas"] == 1
      assert st.streams["KV_serviceradar_cutover"]["config"]["allow_direct"] == true
      assert st.cutover_value == "open"

      for bucket <- ~w(telemetry_block_leases SERVICERADAR_WRITER_LEASES) do
        config = st.streams["KV_#{bucket}"]["config"]
        assert config["subjects"] == ["$KV.#{bucket}.>"]
        assert config["max_msgs_per_subject"] == 1
        assert config["max_bytes"] == 4_194_304
        if bucket == "telemetry_block_leases", do: assert(config["max_age"] == 60_000_000_000)
      end

      # Sharded high-volume streams: 16 shards (b000..b015), 8 wire blocks each.
      for {stream, family, subject} <- [
            {"events", "logs", "logs.>"},
            {"events", "events", "events.>"},
            {"metrics", "metrics", "metrics.>"}
          ] do
        prefix = String.replace_suffix(subject, ".>", "")
        key = "#{stream}.serviceradar-event-writer-#{family}-b000"
        assert st.durables[key]["max_ack_pending"] == 1_024
        filters = st.durables[key]["filter_subjects"]
        assert length(filters) <= 64
        assert "#{prefix}.v1.b000.>" in filters
        assert "#{prefix}.v1.b007.>" in filters
        refute subject in filters

        for shard <- 1..15 do
          token = String.pad_leading(Integer.to_string(shard), 3, "0")
          durable = st.durables["#{stream}.serviceradar-event-writer-#{family}-b#{token}"]

          expected =
            for b <- (shard * 8)..(shard * 8 + 7),
                do: "#{prefix}.v1.b#{String.pad_leading(Integer.to_string(b), 3, "0")}.>"

          assert durable["filter_subjects"] == expected
        end

        refute Map.has_key?(st.durables, "#{stream}.serviceradar-event-writer-#{family}-b016")
      end

      # Single-leased low-volume ordered streams.
      for {stream, family, subject} <- [
            {"events", "bmp-causal", "bmp.events.>"},
            {"events", "siem-causal", "siem.events.>"},
            {"analytics_predictions", "analytics-inventory", "signals.analytics.inventory.>"},
            {"analytics_predictions", "analytics-predictions", "signals.analytics.predictions.>"},
            {"trivy_reports", "trivy", "trivy.report.>"},
            {"ARANCINI_CAUSAL", "arancini-causal", "arancini.updates.>"},
            {"ARANCINI_CAUSAL", "arancini-peers", "arancini.peers.>"}
          ] do
        durable = st.durables["#{stream}.serviceradar-event-writer-#{family}"]
        assert durable["max_ack_pending"] == 1_024
        assert durable["filter_subject"] == subject
        refute Map.has_key?(st.durables, "#{stream}.serviceradar-event-writer-#{family}-b000")
      end

      for {family, subject} <- [{"pdns-ocsf", "pdns.ocsf"}, {"falco", "falco.logs"}] do
        durable = st.durables["events.serviceradar-event-writer-#{family}"]
        assert durable["filter_subjects"] == [subject, "#{subject}.v1.>"]
        assert "#{subject}.v1.>" in st.streams["events"]["config"]["subjects"]
      end

      assert "collectorlogs" in st.streams["events"]["config"]["subjects"]

      for prefix <- ~w(events.otlp events.custom edge.example),
          suffix <- ~w(traces.raw metrics.raw metrics.derived) do
        subject = "#{prefix}.#{suffix}"

        if prefix == "edge.example",
          do: assert(subject in st.streams["events"]["config"]["subjects"])

        owners =
          for family <- ~w(events logs),
              filter <-
                st.durables["events.serviceradar-event-writer-#{family}-b000"]["filter_subjects"],
              matches?(String.split(filter, "."), String.split(subject, ".")),
              do: family

        assert owners == ["events"]
      end

      for {subject, expected} <- [
            {"collectorlogs", [0]},
            {"logs.collector.only.example", [0]},
            {"logs.deployed.custom.example", [0]},
            {"logs.custom.region.example", [0]},
            {"logs.v1.b000.example", [0]},
            {"logs.v1.b007.example", [0]},
            {"logs.v1.b008.example", [1]},
            {"logs.v1.b017.example", [2]},
            {"logs.v1.b127.example", [15]}
          ] do
        matches =
          for shard <- 0..15,
              token = String.pad_leading(Integer.to_string(shard), 3, "0"),
              config = st.durables["events.serviceradar-event-writer-logs-b#{token}"],
              filter <- config["filter_subjects"] || [config["filter_subject"]],
              matches?(String.split(filter, "."), String.split(subject, ".")),
              do: shard

        assert matches == expected
      end

      assert st.streams["SNMP_TRAPS"]["config"]["retention"] == "workqueue"

      assert st.durables["SNMP_TRAPS.serviceradar-event-writer-snmp-traps"]["filter_subject"] ==
               "traps.snmp.v1.>"

      logs_key = "events.serviceradar-event-writer-logs-b000"

      Agent.update(streams, fn state ->
        update_in(state, [:durables, logs_key, "filter_subjects"], &["otel.metrics.raw" | &1])
      end)

      assert :ok =
               StateStreamReconciler.reconcile_with(request,
                 profile: :compact,
                 otlp_subjects: %{logs: [], prefixes: []},
                 max_bytes: 512_000_000
               )

      assert Agent.get(streams, & &1.streams["STATE_V1"]["config"]["max_bytes"]) == 512_000_000
      assert "STATE_V1" in Agent.get(streams, & &1.updates)
      updated = Agent.get(streams, & &1.durables)

      assert "edge.example.metrics.raw" in updated["events.serviceradar-event-writer-events-b000"][
               "filter_subjects"
             ]

      refute "otel.metrics.raw" in updated[logs_key]["filter_subjects"]

      assert "collectorlogs" in updated["events.serviceradar-event-writer-logs-b000"][
               "filter_subjects"
             ]
    end
  end

  defp matches?([">"], [_ | _]), do: true

  defp matches?([head | rest], [token | tail]) when head == "*" or head == token,
    do: matches?(rest, tail)

  defp matches?([], []), do: true
  defp matches?(_, _), do: false

  defmodule FakeGnat do
    @moduledoc false
    use GenServer

    def start_link(args), do: GenServer.start_link(__MODULE__, args)

    @impl true
    def init({parent, pub_handler}),
      do: {:ok, %{parent: parent, pub_handler: pub_handler, next_sid: 1, subs: %{}}}

    @impl true
    def handle_call({:sub, subscriber, topic, _opts}, _from, state) do
      sid = state.next_sid
      send(state.parent, {:gnat_sub, topic, sid})

      {:reply, {:ok, sid},
       %{state | next_sid: sid + 1, subs: Map.put(state.subs, topic, {subscriber, sid})}}
    end

    def handle_call({:unsub, sid, _opts}, _from, state) do
      send(state.parent, {:gnat_unsub, sid})
      {:reply, :ok, state}
    end

    def handle_call({:pub, subject, payload, opts}, _from, state) do
      send(state.parent, {:gnat_pub, subject, payload})

      if is_function(state.pub_handler, 5) do
        state.pub_handler.(self(), subject, payload, opts, state.subs)
      end

      {:reply, :ok, state}
    end
  end

  defp start_fake_gnat(parent, pub_handler \\ nil) do
    start_supervised!({FakeGnat, {parent, pub_handler}}, id: make_ref())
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
