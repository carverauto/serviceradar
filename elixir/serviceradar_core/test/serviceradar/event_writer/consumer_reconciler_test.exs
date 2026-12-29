defmodule ServiceRadar.EventWriter.ConsumerReconcilerTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias ServiceRadar.EventWriter.Config
  alias ServiceRadar.EventWriter.ConsumerReconciler
  alias ServiceRadar.EventWriter.EdgeRecordStreamCutover
  alias ServiceRadar.TestSupport.ReconcilerBrokers.EdgeCutoverServer
  alias ServiceRadar.TestSupport.ReconcilerBrokers.PlacementFailingConnection

  @moduletag :db_free

  defmodule RecordingStreamHealth do
    @moduledoc false
    @behaviour ServiceRadar.EventWriter.StreamHealth

    @impl true
    def consumer_setup_failed(stream, reason, attempt) do
      send(:event_writer_reconciler_test, {:setup_failed, stream, reason, attempt})
      :ok
    end

    @impl true
    def consumer_setup_recovered(stream, attempts) do
      send(:event_writer_reconciler_test, {:setup_recovered, stream, attempts})
      :ok
    end
  end

  setup do
    Process.register(self(), :event_writer_reconciler_test)

    scans = %{name: "SCAN_RESULTS", stream_name: "scan_results", subject: "scans.results.>"}
    mtr = %{name: "MTR_RESULTS", stream_name: "mtr_results", subject: "mtr.results.>"}

    config = %Config{
      consumer_name: "serviceradar-event-writer",
      streams: [scans, mtr],
      retired_consumers: [
        %{stream_name: "events", consumer_name: "log-promotion"},
        %{stream_name: "events", consumer_name: "already-gone"},
        %{stream_name: "events", consumer_name: "server-refuses"}
      ]
    }

    %{config: config}
  end

  test "a stream NATS cannot place does not hold back the others or delete a retired durable",
       %{config: config} do
    state = connected(start_supervised!({PlacementFailingConnection, {self(), 1}}), config)

    {state, log} = with_log(fn -> ConsumerReconciler.ensure_all(state) end)

    # A placement refusal is not transient: it is an error on its first attempt.
    assert log =~ ~s([error] Failed to initialize EventWriter durable consumer name="MTR_RESULTS")
    assert Map.keys(state.failed) == ["MTR_RESULTS"]
    assert_received {:setup_failed, "MTR_RESULTS", %{"err_code" => 10_005}, 1}

    topics = topics()

    assert "$JS.API.CONSUMER.DURABLE.CREATE.scan_results.serviceradar-event-writer-scan-results" in topics

    # The failing stream may be a retired durable's replacement.
    refute Enum.any?(topics, &String.contains?(&1, ".CONSUMER.DELETE."))
  end

  # During a NATS rolling restart the connection is gone (`:noproc`) until the reconnect.
  test "a NATS restart is a warning while a stream retries within its bound, then an error once",
       %{config: config} do
    conn = spawn(fn -> :ok end)
    ref = Process.monitor(conn)
    assert_receive {:DOWN, ^ref, :process, ^conn, _reason}

    test_pid = self()
    handler = "reconciler-transient-#{System.unique_integer([:positive])}"

    :telemetry.attach(
      handler,
      [:serviceradar, :event_writer, :consumer_setup, :transient_bound_exceeded],
      fn _event, %{attempt: attempt}, %{stream: stream}, _ ->
        send(test_pid, {:transient_bound_exceeded, stream, attempt})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler) end)

    retry = fn state ->
      {{:noreply, state}, log} =
        with_log(fn ->
          ConsumerReconciler.handle_info({:retry_stream, conn, "MTR_RESULTS"}, state)
        end)

      {state, log}
    end

    {state, log} = with_log(fn -> ConsumerReconciler.ensure_all(connected(conn, config)) end)
    assert %{"MTR_RESULTS" => _} = state.failed
    assert log =~ "[warning]"
    assert log =~ "noproc"
    refute log =~ "[error]"

    state =
      Enum.reduce(2..8, state, fn _attempt, state ->
        {state, log} = retry.(state)
        refute log =~ "[error]"
        state
      end)

    refute_received {:transient_bound_exceeded, _, _}

    {state, log} = retry.(state)
    assert log =~ "[error]"
    assert log =~ ~s(Failed to initialize EventWriter durable consumer name="MTR_RESULTS")
    assert_received {:transient_bound_exceeded, "MTR_RESULTS", 9}

    {state, log} = retry.(state)
    refute log =~ "[error]"

    {state, log} = with_log(fn -> ConsumerReconciler.ensure_all(%{state | failed: %{}}) end)
    assert %{"MTR_RESULTS" => %{attempt: 11}} = state.failed
    assert log =~ "still failing"
    refute log =~ "[error]"
    refute_received {:transient_bound_exceeded, _, _}
  end

  test "the failed stream is retried alone and the retired durables go once all are up",
       %{config: config} do
    state = connected(start_supervised!({PlacementFailingConnection, {self(), 0}}), config)
    mtr = Enum.find(config.streams, &(&1.name == "MTR_RESULTS"))

    state = %{
      state
      | failed: %{"MTR_RESULTS" => %{stream: mtr, attempt: 1}},
        degraded: %{"MTR_RESULTS" => 1}
    }

    {{:noreply, state}, log} =
      with_log(fn ->
        ConsumerReconciler.handle_info({:retry_stream, state.conn, "MTR_RESULTS"}, state)
      end)

    assert state.failed == %{}
    assert state.degraded == %{}
    assert_received {:setup_recovered, "MTR_RESULTS", 1}

    topics = topics()
    refute Enum.any?(topics, &String.contains?(&1, ".CONSUMER.DURABLE.CREATE.scan_results."))
    assert "$JS.API.CONSUMER.DELETE.events.log-promotion" in topics
    assert "$JS.API.CONSUMER.DELETE.events.already-gone" in topics
    assert "$JS.API.CONSUMER.DELETE.events.server-refuses" in topics

    # An absent durable is already retired; only the refused delete is a warning.
    assert log =~ "could not delete retired JetStream consumer events/server-refuses"
    refute log =~ "events/already-gone"
  end

  test "a retry scheduled for an earlier connection is ignored", %{config: config} do
    state = connected(start_supervised!({PlacementFailingConnection, {self(), 0}}), config)
    mtr = Enum.find(config.streams, &(&1.name == "MTR_RESULTS"))
    state = %{state | failed: %{"MTR_RESULTS" => %{stream: mtr, attempt: 1}}}
    stale_conn = spawn(fn -> :ok end)

    assert {:noreply, ^state} =
             ConsumerReconciler.handle_info({:retry_stream, stale_conn, "MTR_RESULTS"}, state)

    assert topics() == []
  end

  test "the edge-retention tick reschedules itself while disconnected without touching NATS",
       %{config: config} do
    config = %{
      config
      | streams: [Config.edge_record_stream(), Config.edge_record_audit_stream()],
        ownership_reconcile_interval_ms: 20
    }

    state = %ConsumerReconciler{config: config, connected: false}

    assert {:noreply, ^state} =
             ConsumerReconciler.handle_info(:edge_retention_reconcile, state)

    assert_receive :edge_retention_reconcile, 1_000
    assert topics() == []
  end

  # One process holds at most one global cutover lock: OTP logs
  # "registered under several names" and refuses the second registration,
  # which the reconciler would misread as "another core holds it". While this
  # core drains one stream, the other stream waits for the next tick.
  test "a second stream cutover waits while this core holds a cutover lock",
       %{config: config} do
    {bulk_name, audit_name, state} = cutover_state(config, 5)

    {{:noreply, state}, log} =
      with_log(fn -> ConsumerReconciler.handle_info(:edge_retention_reconcile, state) end)

    assert Map.keys(state.edge_cutovers) == [bulk_name]
    assert :global.whereis_name({EdgeRecordStreamCutover, bulk_name}) == self()
    assert :global.whereis_name({EdgeRecordStreamCutover, audit_name}) == :undefined
    refute log =~ "registered under several names"

    assert [{"$JS.API.STREAM.UPDATE." <> ^bulk_name, body}] =
             for({"$JS.API.STREAM.UPDATE." <> _, _} = request <- requests(), do: request)

    assert Jason.decode!(body)["sealed"] == true
    refute Enum.any?(topics(), &String.starts_with?(&1, "$JS.API.STREAM.DELETE."))
    refute Enum.any?(topics(), &String.contains?(&1, ".CONSUMER."))

    on_exit(fn -> :global.unregister_name({EdgeRecordStreamCutover, bulk_name}) end)
  end

  # The wait is not a stall: once the first stream cuts over and releases its
  # lock, the next tick starts the waiting stream, which then cuts over too.
  test "a waiting stream cutover starts once the first stream cuts over",
       %{config: config} do
    {bulk_name, audit_name, state} = cutover_state(config, 0)

    {{:noreply, state}, log1} =
      with_log(fn -> ConsumerReconciler.handle_info(:edge_retention_reconcile, state) end)

    assert Map.keys(state.edge_cutovers) == [bulk_name]

    {{:noreply, state}, _log2} =
      with_log(fn ->
        ConsumerReconciler.handle_info({:edge_cutover_poll, state.conn, bulk_name}, state)
      end)

    assert state.edge_cutovers == %{}
    assert :global.whereis_name({EdgeRecordStreamCutover, bulk_name}) == :undefined

    {{:noreply, state}, log3} =
      with_log(fn -> ConsumerReconciler.handle_info(:edge_retention_reconcile, state) end)

    assert Map.keys(state.edge_cutovers) == [audit_name]
    assert :global.whereis_name({EdgeRecordStreamCutover, audit_name}) == self()

    {{:noreply, state}, _log4} =
      with_log(fn ->
        ConsumerReconciler.handle_info({:edge_cutover_poll, state.conn, audit_name}, state)
      end)

    assert state.edge_cutovers == %{}
    assert :global.whereis_name({EdgeRecordStreamCutover, audit_name}) == :undefined

    refute log1 <> log3 =~ "registered under several names"

    deletes =
      for {"$JS.API.STREAM.DELETE." <> name, _} <- requests(), do: name

    assert Enum.sort(deletes) == Enum.sort([bulk_name, audit_name])
  end

  # A sealed stream is mid-cutover: its shape belongs to the cutover, so
  # ensure must not reshape it (JetStream refuses the update) and must not
  # report the stream as failed. The durable is still set up, and the cutover
  # finishes the conversion on its next pass.
  test "ensure on a sealed stream skips the shape update and still sets up the durable",
       %{config: config} do
    bulk = Config.edge_record_stream()
    bulk_name = Config.jetstream_stream_name(bulk)

    servers = %{
      bulk_name => %{
        subject: bulk.subject,
        retention: "limits",
        sealed: true,
        stored: 1_024,
        deleted: false,
        pending: 0,
        consumer_exists: false,
        create_error: "stream name is already in use"
      }
    }

    conn = start_supervised!({EdgeCutoverServer, {self(), servers}})

    config = %{
      config
      | consumer_name: "cutover-test-writer",
        streams: [bulk],
        retired_consumers: []
    }

    log = capture_log(fn -> assert :ok = ConsumerReconciler.ensure_stream(conn, config, bulk) end)

    refute log =~ "Failed to initialize"

    reqs = requests()

    assert Enum.empty?(for {"$JS.API.STREAM.UPDATE." <> _, _} <- reqs, do: :update)

    refute Enum.any?(reqs, fn {topic, _} ->
             String.starts_with?(topic, "$JS.API.STREAM.DELETE.")
           end)

    assert Enum.any?(reqs, fn {topic, _} ->
             String.starts_with?(topic, "$JS.API.CONSUMER.DURABLE.CREATE.#{bulk_name}.")
           end)
  end

  defp cutover_state(config, pending) do
    streams = [Config.edge_record_stream(), Config.edge_record_audit_stream()]
    bulk_name = Config.jetstream_stream_name(hd(streams))
    audit_name = Config.jetstream_stream_name(hd(tl(streams)))

    servers =
      Map.new(streams, fn stream ->
        {Config.jetstream_stream_name(stream),
         %{
           subject: stream.subject,
           retention: "limits",
           sealed: false,
           stored: 1_024,
           deleted: false,
           pending: pending,
           consumer_exists: true,
           create_error: nil
         }}
      end)

    conn = start_supervised!({EdgeCutoverServer, {self(), servers}})

    config = %{
      config
      | consumer_name: "cutover-test-writer",
        streams: streams,
        retired_consumers: [],
        ownership_reconcile_interval_ms: 20
    }

    state = %ConsumerReconciler{
      config: config,
      conn: conn,
      monitor: make_ref(),
      connected: true,
      stream_health: RecordingStreamHealth,
      owned_streams: %{}
    }

    {bulk_name, audit_name, state}
  end

  # One health event per transition for the whole deployment, however many
  # reconnects it takes: the reconciler is the only reporter.
  test "a stream degraded across a reconnect is reported degraded once and recovered once",
       %{config: config} do
    conn = start_supervised!({PlacementFailingConnection, {self(), 2}})
    state = capture_log_result(fn -> ConsumerReconciler.ensure_all(connected(conn, config)) end)
    assert_received {:setup_failed, "MTR_RESULTS", _reason, 1}

    # The connection drops; the reconnect sets every stream up again.
    {:noreply, state} =
      capture_log_result(fn ->
        ConsumerReconciler.handle_info({:DOWN, state.monitor, :process, conn, :closed}, state)
      end)

    assert state.failed == %{}
    assert state.degraded == %{"MTR_RESULTS" => 1}
    state = %{state | conn: conn, connected: true}

    state = capture_log_result(fn -> ConsumerReconciler.ensure_all(state) end)
    assert_received {:setup_failed, "MTR_RESULTS", _reason, 2}
    refute_received {:setup_recovered, _, _}

    state = capture_log_result(fn -> ConsumerReconciler.ensure_all(%{state | failed: %{}}) end)
    assert_received {:setup_recovered, "MTR_RESULTS", 2}
    assert state.degraded == %{}

    capture_log_result(fn -> ConsumerReconciler.ensure_all(state) end)
    refute_received {:setup_recovered, _, _}
  end

  # Every worker replica gets the in-flight budget one EventWriter had, so the
  # shared durable's ceiling is that times the pipelines bound to it.
  test "only unordered sources get shared durables with one acknowledgement window" do
    conn = start_supervised!({PlacementFailingConnection, {self(), 0}})

    predictions = %{
      name: "ANALYTICS_PREDICTIONS",
      stream_name: "analytics_predictions",
      subject: "signals.analytics.predictions.>"
    }

    metrics = %{name: "METRICS", stream_name: "metrics", subject: "metrics.>"}

    flows = %{
      name: "NETFLOW_RAW",
      stream_name: "flows",
      subject: "flows.raw.netflow",
      consumer_max_ack_pending: 1024
    }

    config = %Config{
      consumer_name: "serviceradar-event-writer",
      max_ack_pending: 256,
      streams: [predictions, metrics, Config.scan_results_stream(), flows]
    }

    for stream <- config.streams,
        do: assert(:ok = ConsumerReconciler.ensure_stream(conn, config, stream))

    assert created_max_ack_pending() == %{
             "serviceradar-event-writer-scan-results" => 256,
             "serviceradar-event-writer-netflow-raw" => 1024
           }
  end

  defp connected(conn, config) do
    %ConsumerReconciler{
      config: config,
      conn: conn,
      monitor: make_ref(),
      connected: true,
      stream_health: RecordingStreamHealth,
      owned_streams: %{}
    }
  end

  defp created_max_ack_pending do
    for {"$JS.API.CONSUMER.DURABLE.CREATE." <> _, body} <- requests(), into: %{} do
      %{"config" => config} = Jason.decode!(body)
      {config["durable_name"], config["max_ack_pending"]}
    end
  end

  defp topics, do: Enum.map(requests(), &elem(&1, 0))

  defp requests(acc \\ []) do
    receive do
      {:jetstream_request, topic, body} -> requests([{topic, body} | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp capture_log_result(fun) do
    parent = self()
    capture_log(fn -> send(parent, {:captured_result, fun.()}) end)
    assert_received {:captured_result, result}
    result
  end
end
