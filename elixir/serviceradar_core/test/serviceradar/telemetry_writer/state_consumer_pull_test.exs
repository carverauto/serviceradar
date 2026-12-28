defmodule ServiceRadar.TelemetryWriter.StateConsumerPullTest do
  use ExUnit.Case, async: false

  alias ServiceRadar.TelemetryWriter.StateConsumer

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
        for family <- leased, block <- 0..127 do
          token = "b" <> String.pad_leading(Integer.to_string(block), 3, "0")

          {:leased_block, family, block, "state-v1-#{family}-#{token}",
           "state.v1.#{family}.#{token}"}
        end

      assert length(durables) == 780
      assert MapSet.size(MapSet.new(durables, & &1.durable_name)) == 780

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
end
