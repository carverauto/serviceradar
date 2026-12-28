defmodule ServiceRadar.Webhooks.RecordConsumerTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias ServiceRadar.Webhooks.RecordConsumer

  @moduletag :db_free

  test "durable_options targets ADDON_RECORDS without owning or falling back" do
    opts = RecordConsumer.durable_options()

    assert opts[:stream_name] == "ADDON_RECORDS"
    assert opts[:consumer_name] == "serviceradar-webhook-records"
    assert opts[:filter_subject] == "addons.records.webhook.v1"
    assert opts[:ensure_stream] == false
    assert opts[:allow_stream_fallback] == false
    assert opts[:ack_policy] == :explicit
    assert opts[:max_deliver] == -1
  end

  test "pull_request_payload uses no_wait without expires" do
    decoded = Jason.decode!(RecordConsumer.pull_request_payload(10))

    assert decoded == %{"batch" => 10, "no_wait" => true}
    refute Map.has_key?(decoded, "expires")
  end

  test "handle_delivery maps Gnat headers and subject and settles ack/nak signals" do
    test_pid = self()
    ack_fun = fn signal -> send(test_pid, {:ack, signal}) end

    msg = %{
      topic: "addons.records.webhook.v1",
      headers: [{"sr-agent-id", "agent-1"}, {"sr-addon-instance", "inst-1"}],
      body: ~s({"schema":"applied.v1"})
    }

    assert {:ok, :applied} =
             RecordConsumer.handle_delivery(msg, ack_fun,
               consume_fun: fn received ->
                 send(test_pid, {:consumed, received})
                 :applied
               end
             )

    assert_received {:consumed,
                     %{
                       metadata: %{
                         headers: [{"sr-agent-id", "agent-1"}, {"sr-addon-instance", "inst-1"}],
                         subject: "addons.records.webhook.v1"
                       },
                       data: ~s({"schema":"applied.v1"})
                     }}

    assert_received {:ack, "+ACK"}

    log =
      capture_log(fn ->
        assert {:rejected, :invalid} =
                 RecordConsumer.handle_delivery(msg, ack_fun, consume_fun: fn _ -> :rejected end)
      end)

    assert log =~ "Rejected invalid or unassigned webhook relay record"
    assert_received {:ack, "+ACK"}

    assert {:error, :webhook_publish_failed} =
             RecordConsumer.handle_delivery(msg, ack_fun, consume_fun: fn _ -> :unavailable end)

    assert_received {:ack, "-NAK"}

    capture_log(fn ->
      assert {:error, :webhook_publish_failed} =
               RecordConsumer.handle_delivery(msg, ack_fun,
                 consume_fun: fn _ -> raise "db timeout" end
               )
    end)

    assert_received {:ack, "-NAK"}
  end

  test "process_message rejects wrong subject or missing attested headers" do
    assert :rejected =
             RecordConsumer.process_message(%{
               metadata: %{headers: %{}, subject: "other.subject"},
               data: "{}"
             })

    assert :rejected =
             RecordConsumer.process_message(%{
               metadata: %{
                 headers: [{"sr-agent-id", "agent-1"}],
                 subject: "addons.records.webhook.v1"
               },
               data: "{}"
             })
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

  test "consumer routes real JetStream messages by sid, handles missing sid, and resets dead connections" do
    fake_gnat = start_supervised!({FakeGnat, {self(), nil}}, id: make_ref())

    state = %RecordConsumer{
      inbox_prefix: "_INBOX.webhook_records.test",
      ensured_conns: MapSet.new([fake_gnat])
    }

    assert {:reply, {:ok, inbox, sid}, state} =
             RecordConsumer.handle_call({:register_pull, fake_gnat, self()}, self(), state)

    assert inbox == "_INBOX.webhook_records.test.slot.0"
    assert_received {:gnat_sub, ^inbox, ^sid}

    # Real JetStream wire format: data frame topic is the stream subject, NOT the inbox.
    data_msg = %{
      gnat: fake_gnat,
      sid: sid,
      topic: "addons.records.webhook.v1",
      body: "payload",
      reply_to: "$JS.ACK.ADDON_RECORDS.c.1.1.1.1.0"
    }

    status_msg = %{
      gnat: fake_gnat,
      sid: sid,
      topic: inbox,
      reply_to: nil,
      body: ""
    }

    assert {:noreply, ^state} = RecordConsumer.handle_info({:msg, data_msg}, state)
    assert_received {:msg, ^data_msg}

    assert {:noreply, ^state} = RecordConsumer.handle_info({:msg, status_msg}, state)
    assert_received {:msg, ^status_msg}

    # Missing sid never crashes the GenServer.
    assert {:noreply, ^state} =
             RecordConsumer.handle_info({:msg, %{topic: inbox, body: "no-sid"}}, state)

    # Re-registering after unregister reuses the persistent subscription with zero sub/unsub churn.
    assert {:noreply, released} =
             RecordConsumer.handle_cast({:unregister_pull, fake_gnat, sid, self()}, state)

    assert released.in_use == %{}
    assert released.inflight_by_sid == %{}

    assert {:reply, {:ok, ^inbox, ^sid}, reused} =
             RecordConsumer.handle_call({:register_pull, fake_gnat, self()}, self(), released)

    refute_received {:gnat_sub, _, _}
    refute_received {:gnat_unsub, _}

    # Dead task releases its active pull without losing the persistent subscription.
    poll_ref = make_ref()
    dead_state = %{reused | polling_ref: poll_ref}

    assert {:noreply, %{polling_ref: nil, in_use: %{}, inflight_by_sid: %{}}} =
             RecordConsumer.handle_info(
               {:DOWN, poll_ref, :process, self(), :killed},
               dead_state
             )

    # Connection :DOWN cleans only its own state, preserving another conn's same numeric sid.
    other_pid = spawn(fn -> receive do: (:stop -> :ok) end)
    on_exit(fn -> if Process.alive?(other_pid), do: send(other_pid, :stop) end)
    mon_ref = make_ref()

    multi_state = %{
      reused
      | conn_monitors: %{mon_ref => fake_gnat},
        in_use: Map.put(reused.in_use, :other_conn, {sid, other_pid})
    }

    assert {:noreply, after_down} =
             RecordConsumer.handle_info(
               {:DOWN, mon_ref, :process, fake_gnat, :noproc},
               multi_state
             )

    assert after_down.conn_monitors == %{}
    refute Map.has_key?(after_down.subscriptions, fake_gnat)
    refute MapSet.member?(after_down.ensured_conns, fake_gnat)
    assert Map.get(after_down.inflight_by_sid, sid) == other_pid

    # Stale frame from dead conn is NOT misrouted to :other_conn's pull with the same sid.
    assert {:noreply, ^after_down} = RecordConsumer.handle_info({:msg, data_msg}, after_down)
    refute_received {:msg, ^data_msg}

    # terminate/2 unsubscribes persistent subscriptions.
    assert :ok = RecordConsumer.terminate(:normal, reused)
    assert_received {:gnat_unsub, ^sid}

    poll_ref = make_ref()

    poll_state = %RecordConsumer{
      polling_ref: poll_ref,
      pull_interval_ms: 50
    }

    assert {:noreply,
            %{
              polling_ref: nil,
              acked: 2,
              nacked: 1,
              rejected: 3,
              ensured_conns: updated_ensured
            }} =
             RecordConsumer.handle_info(
               {poll_ref, {:ok, :conn_1, true, 2, 1, 3}},
               poll_state
             )

    assert MapSet.member?(updated_ensured, :conn_1)
    assert_received :poll
  end

  test "end-to-end pull routes stream-subject JetStream delivery and reuses persistent subscription" do
    parent = self()

    pulls = :atomics.new(1, [])

    handler = fn conn, subject, _payload, opts, sub_map ->
      if String.starts_with?(subject, "$JS.API.CONSUMER.MSG.NEXT.") do
        inbox = Keyword.fetch!(opts, :reply_to)
        {subscriber, sid} = Map.fetch!(sub_map, inbox)
        delivery = :atomics.add_get(pulls, 1, 1)

        # Only two deliveries. An empty third pull stops the immediate repoll loop.
        if delivery <= 2 do
          send(parent, {:pull_requested, delivery, inbox, sid})

          send(
            subscriber,
            {:msg,
             %{
               gnat: conn,
               sid: sid,
               topic: "addons.records.webhook.v1",
               reply_to: "$JS.ACK.ADDON_RECORDS.serviceradar-webhook-records.#{delivery}",
               body: ~s({"schema":"applied.v1","delivery":#{delivery}})
             }}
          )
        else
          send(parent, {:drained, sid})
        end

        send(subscriber, {:msg, %{gnat: conn, sid: sid, topic: inbox, reply_to: nil, body: ""}})
      end
    end

    fake_gnat = start_supervised!({FakeGnat, {parent, handler}}, id: make_ref())

    consumer =
      start_supervised!(
        {RecordConsumer,
         name: :webhook_record_consumer_sid_e2e,
         poll_on_boot: false,
         inbox_prefix: "_INBOX.webhook_records.e2e",
         pull_interval_ms: 5_000,
         connect_fun: fn -> {:ok, fake_gnat} end,
         ensure_durable_fun: fn _conn, _opts -> :ok end,
         consume_fun: fn msg ->
           send(parent, {:consumed, msg.metadata.subject, msg.data})
           :applied
         end},
        id: :webhook_record_consumer_sid_e2e
      )

    send(consumer, :poll)
    assert_receive {:gnat_sub, "_INBOX.webhook_records.e2e.slot.0", sid}

    for delivery <- 1..2 do
      expected_body = ~s({"schema":"applied.v1","delivery":#{delivery}})
      expected_ack = "$JS.ACK.ADDON_RECORDS.serviceradar-webhook-records.#{delivery}"

      assert_receive {:pull_requested, ^delivery, "_INBOX.webhook_records.e2e.slot.0", ^sid}
      assert_receive {:consumed, "addons.records.webhook.v1", ^expected_body}
      assert_receive {:gnat_pub, ^expected_ack, "+ACK"}
    end

    assert_receive {:drained, ^sid}
    refute_received {:gnat_pub, "$JS.ACK." <> _, _}
    refute_received {:gnat_sub, _, _}
    refute_received {:gnat_unsub, _}
  end
end
