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

  test "consumer routes inflight messages, unregisters pulls, tracks stats, and resets dead connections" do
    inbox = "_INBOX.webhook_records.test.1"
    msg = %{topic: inbox, body: "payload", reply_to: "$JS.ACK.ADDON_RECORDS.c.1.1.1.1.0"}
    state = %RecordConsumer{inflight: %{inbox => self()}}

    assert {:noreply, ^state} = RecordConsumer.handle_info({:msg, msg}, state)
    assert_received {:msg, ^msg}

    assert {:noreply, %{inflight: %{}}} =
             RecordConsumer.handle_cast({:unregister_pull, inbox, self()}, state)

    mon_ref = make_ref()

    conn_state = %RecordConsumer{
      conn_monitors: %{mon_ref => :fake_conn},
      subscriptions: %{:fake_conn => 42},
      ensured_conns: MapSet.new([:fake_conn])
    }

    assert {:noreply, %{conn_monitors: %{}, subscriptions: %{}, ensured_conns: ensured}} =
             RecordConsumer.handle_info({:DOWN, mon_ref, :process, self(), :noproc}, conn_state)

    assert MapSet.size(ensured) == 0

    poll_ref = make_ref()

    poll_state = %RecordConsumer{
      polling_ref: poll_ref,
      polling_inbox: inbox,
      pull_interval_ms: 50
    }

    assert {:noreply,
            %{
              polling_ref: nil,
              polling_inbox: nil,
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
end
