defmodule ServiceRadar.EventWriter.Producer do
  @moduledoc """
  Broadway producer for NATS JetStream.

  Connects to NATS JetStream and consumes messages from configured streams,
  delivering them to the Broadway pipeline for processing.

  ## Implementation Notes

  This producer binds one durable PULL consumer per configured stream. Every
  core replica runs one, and they all bind the same durables, so JetStream gives
  each message to exactly one replica's pull request (the JetStream form of a
  NATS queue group). The producer never creates, updates or deletes a stream or
  consumer: `ServiceRadar.EventWriter.ConsumerReconciler` does that once, on the
  coordinator, and a durable it has not created yet is retried here with backoff.
  Each producer pulls into reply inboxes unique to it (see `pull_subject/2`).

  It asks JetStream for messages only when Broadway has downstream demand and
  local in-flight capacity. Flow control therefore has two enforcement points:

    1. **Server-side**: `max_ack_pending` caps delivered-but-unacked messages for
       each durable, shared by every replica bound to it. In pull mode this is
       a safety ceiling, not a push prefetch target.
    2. **Producer-side**: `@max_buffered_messages` caps the in-process buffer of
       messages already fetched and waiting on Broadway demand. Anything beyond
       the cap is NAK'd back to the server instead of being retained in this
       process's heap.

  Broadway demand drains the buffer; messages are acked only after the pipeline
  finishes processing them, which is what releases the server's `max_ack_pending`
  budget and pulls the next batch.

  ## Message Format

  Each message delivered to Broadway has:
  - `data` - The message payload (binary)
  - `metadata` - Map containing `:subject`, `:destination_template`, `:reply_to`, `:headers`
  - `ack_data` - Data needed for acknowledgment

  ## Acknowledgment

  Messages are acknowledged after successful processing by the Broadway pipeline.
  Failed messages are NAK'd for redelivery according to the consumer's retry policy.
  """

  @behaviour Broadway.Producer

  use GenStage

  alias Gnat.Jetstream.API.Consumer, as: JetstreamConsumerApi
  alias ServiceRadar.EventWriter.Config
  alias ServiceRadar.EventWriter.ConsumerSetup
  alias ServiceRadar.EventWriter.JetStreamAck
  alias ServiceRadar.EventWriter.Telemetry, as: EventWriterTelemetry
  alias ServiceRadar.NATS.JetstreamConsumer

  require Logger

  # Used only when long-poll expires is disabled (legacy no_wait path).
  @fetch_interval 100
  # Slow idle tick while long-polling so reconnect hygiene still runs.
  @long_poll_idle_interval 5_000
  # Slack added to pull_expires so a late empty-status can still arrive.
  @long_poll_stale_slack_ms 5_000
  # no_wait pulls should return immediately; 5s covers a lost reply.
  @no_wait_stale_pull_timeout_ms 5_000
  # JetStream no_wait pulls with 0 < delivered < batch terminate silently
  # without a 404 status reply. Clear the leftover budget quietly once a
  # partial no_wait pull has been idle past this settle window.
  @no_wait_partial_settle_ms 200

  # Hard cap on the number of fully-formed Broadway events buffered in this
  # process while waiting for downstream demand. Sized off the configured
  # per-consumer max_ack_pending so the in-process buffer never exceeds what the
  # server is allowed to push, with a small multiplier for the (few) consumers
  # that share this producer. Messages beyond the cap are NAK'd so the server
  # retains them rather than this process growing its heap.
  @buffer_multiplier 2
  @min_buffer 64

  defstruct [
    :config,
    :conn,
    :consumer_context,
    :demand,
    :connected,
    :streams,
    :pending_messages,
    :pending_count,
    :pull_inflight,
    :pull_inflight_by_subject,
    :pull_inflight_started_at,
    :pull_inflight_last_msg_at,
    :pull_rotation,
    :sid_to_pull_subject,
    :max_buffered,
    :dropped_overflow,
    :pull_subjects,
    :failed_streams,
    :degraded_streams,
    :setup_failures
  ]

  # Client API

  def start_link(%Config{} = config) do
    GenStage.start_link(__MODULE__, config, name: config.producer_name || __MODULE__)
  end

  @doc "Returns the producer's connection and consumer readiness without exposing GenStage internals."
  def status(name \\ __MODULE__) do
    GenStage.call(name, :status, 1_000)
  catch
    :exit, _ -> %{running: false, connected: false, ready: false}
  end

  # GenStage callbacks

  @impl true
  def init(%Config{} = config) do
    # Gnat only exposes start_link. Trap its exit during the short interval
    # before we can unlink it; OTP still handles our supervisor's exit.
    Process.flag(:trap_exit, true)
    max_buffered = max_buffered(config)

    Logger.info("Starting EventWriter producer",
      nats_host: config.nats.host,
      max_ack_pending: config.max_ack_pending,
      max_buffered: max_buffered
    )

    state = %__MODULE__{
      config: config,
      demand: 0,
      connected: false,
      streams: config.streams,
      pending_messages: :queue.new(),
      pending_count: 0,
      pull_inflight: 0,
      pull_inflight_by_subject: %{},
      pull_inflight_started_at: %{},
      pull_inflight_last_msg_at: %{},
      pull_rotation: 0,
      sid_to_pull_subject: %{},
      max_buffered: max_buffered,
      dropped_overflow: 0,
      pull_subjects: MapSet.new(),
      failed_streams: %{},
      degraded_streams: %{},
      setup_failures: 0
    }

    # Start connection asynchronously
    send(self(), :connect)

    {:producer, state}
  end

  @impl true
  def handle_call(:status, _from, state) do
    connected = state.connected and is_pid(state.conn) and Process.alive?(state.conn)
    failed_streams = Map.keys(state.failed_streams)

    {:reply,
     %{
       running: true,
       connected: connected,
       ready: connected and failed_streams == [],
       failed_streams: failed_streams,
       pending_messages: state.pending_count,
       demand: state.demand
     }, [], state}
  end

  @doc false
  # Producer-side buffer ceiling. Derived from the per-consumer server-side
  # max_ack_pending so the in-process buffer can never exceed what the server is
  # allowed to push.
  @spec max_buffered(Config.t()) :: pos_integer()
  def max_buffered(%Config{max_ack_pending: max_ack_pending})
      when is_integer(max_ack_pending) and max_ack_pending > 0 do
    max(@min_buffer, max_ack_pending * @buffer_multiplier)
  end

  def max_buffered(%Config{}), do: max(@min_buffer, Config.default_max_ack_pending())

  @doc """
  How long a pull may stay in `pull_inflight_by_subject` before it is treated as lost.

  Long-poll pipelines get `pull_expires` plus slack so a late empty-status can
  still land. Shared no_wait pulls use a short fixed deadline: they should
  return immediately, so anything still counted after that is a dropped reply
  (consumer leader change, lost inbox frame).
  """
  @spec stale_pull_timeout_ms(Config.t()) :: pos_integer()
  def stale_pull_timeout_ms(%Config{pull_expires_ns: expires})
      when is_integer(expires) and expires > 0 do
    div(expires, 1_000_000) + @long_poll_stale_slack_ms
  end

  def stale_pull_timeout_ms(_config), do: @no_wait_stale_pull_timeout_ms

  @impl true
  def handle_demand(incoming_demand, %{demand: demand} = state) do
    new_demand = demand + incoming_demand
    state = %{state | demand: new_demand}

    if state.connected and new_demand > 0 do
      {messages, state} =
        state
        |> expire_stale_pulls(System.monotonic_time(:millisecond))
        |> drain_pending_messages()
        |> maybe_request_pull_messages()

      {:noreply, messages, state}
    else
      {:noreply, [], state}
    end
  end

  @impl true
  def handle_info(:connect, state) do
    case connect(state.config) do
      {:ok, conn, consumer_context} ->
        Logger.info("EventWriter connected to NATS JetStream")

        :telemetry.execute(
          [:serviceradar, :event_writer, :connected],
          %{count: 1},
          %{host: state.config.nats.host, producer: state.config.producer_name || __MODULE__}
        )

        sid_map = Map.get(consumer_context, :sid_to_pull_subject, %{})

        new_state =
          track_failed_streams(
            %{
              state
              | conn: conn,
                consumer_context: consumer_context,
                connected: true,
                sid_to_pull_subject: sid_map,
                pull_subjects: Map.get(consumer_context, :pull_subjects, MapSet.new()),
                failed_streams: %{},
                setup_failures: 0
            },
            Map.get(consumer_context, :failed_streams, [])
          )

        # Schedule periodic / idle fetch tick (long-poll producers use a slower tick).
        schedule_fetch(new_state)

        {:noreply, [], new_state}

      {:error, reason} ->
        state = record_connect_failure(state, reason)
        delay = reconnect_delay(reason, state.setup_failures)

        Logger.warning(
          "EventWriter NATS connection failed: #{inspect(reason)}, retrying in #{delay}ms..."
        )

        :telemetry.execute(
          [:serviceradar, :event_writer, :connection_failed],
          %{count: 1, attempt: state.setup_failures, retry_in_ms: delay},
          %{reason: inspect(reason), producer: state.config.producer_name || __MODULE__}
        )

        Process.send_after(self(), :connect, delay)
        {:noreply, [], state}
    end
  end

  def handle_info(:fetch, state) do
    handle_info({:fetch, System.monotonic_time(:millisecond)}, state)
  end

  # Retry one stream whose consumer failed to set up. The message carries the
  # connection it was scheduled for, so a retry left over from before a
  # reconnect is dropped: the reconnect set up every stream again.
  def handle_info({:retry_consumer, conn, name}, %{conn: conn, connected: true} = state) do
    case Map.fetch(state.failed_streams, name) do
      {:ok, entry} -> {:noreply, [], retry_failed_consumer(state, name, entry)}
      :error -> {:noreply, [], state}
    end
  end

  def handle_info({:retry_consumer, _stale_conn, _name}, state), do: {:noreply, [], state}

  def handle_info({:fetch, now_ms}, state) when is_integer(now_ms) do
    state = expire_stale_pulls(state, now_ms)

    if state.connected and state.demand > 0 do
      {messages, state} =
        state
        |> drain_pending_messages()
        |> maybe_request_pull_messages()

      schedule_fetch(state)
      {:noreply, messages, state}
    else
      schedule_fetch(state)
      {:noreply, [], state}
    end
  end

  def handle_info({:DOWN, _ref, :process, pid, reason}, %{conn: conn} = state) when pid == conn do
    {setup_failures, delay} = schedule_reconnect_after_down(pid, reason, state.setup_failures)

    :telemetry.execute(
      [:serviceradar, :event_writer, :disconnected],
      %{count: 1, retry_in_ms: delay},
      %{reason: inspect(reason), producer: state.config.producer_name || __MODULE__}
    )

    {:noreply, [],
     %{
       state
       | connected: false,
         conn: nil,
         consumer_context: nil,
         pull_inflight: 0,
         pull_inflight_by_subject: %{},
         pull_inflight_started_at: %{},
         pull_inflight_last_msg_at: %{},
         failed_streams: %{},
         setup_failures: setup_failures
     }}
  end

  # Handle incoming NATS messages from JetStream pull reply subjects.
  def handle_info({:msg, %{body: body, topic: subject, reply_to: reply_to} = msg}, state) do
    # Data messages carry the original JetStream subject on :topic; status/empty
    # pulls carry the pull inbox topic. Inflight accounting is always keyed by
    # the pull inbox subject, resolved via Gnat :sid when present.
    pull_key = pull_key_for_msg(msg, state)

    cond do
      pull_status_message?(msg, state) ->
        # Expiry/empty status: free the outstanding pull slot. Immediate repull
        # only for long-poll mode — no_wait shared consumers must keep 100ms pacing.
        state = clear_pull_inflight(state, pull_key)
        EventWriterTelemetry.emit_queue(state, :pull_status, pull_key)

        if state.connected and state.demand > 0 and long_poll_mode?(state) do
          {messages, state} =
            state
            |> drain_pending_messages()
            |> maybe_request_pull_messages()

          {:noreply, messages, state}
        else
          {:noreply, [], state}
        end

      state.pending_count >= state.max_buffered ->
        # Producer-side overflow guard: the in-process buffer is full. NAK the
        # message so the server retains it (and respects max_ack_pending) rather
        # than letting this process's heap grow unbounded -- the OOM regression.
        nak_overflow(state.conn, reply_to)

        state =
          state
          |> decrement_pull_inflight(pull_key)
          |> maybe_warn_overflow()

        EventWriterTelemetry.emit_queue(state, :overflow, subject)
        {:noreply, [], state}

      true ->
        state
        |> decrement_pull_inflight(pull_key)
        |> buffer_message(body, subject, reply_to, msg)
    end
  end

  def handle_info(_msg, state) do
    {:noreply, [], state}
  end

  @impl true
  def terminate(_reason, state) do
    ConsumerSetup.close(state.conn)
  end

  # Private functions

  # Buffers a freshly received JetStream message. `pending_messages` is an
  # Erlang queue so enqueue and drain are O(1) per message without list reversal.
  defp buffer_message(state, body, subject, reply_to, msg) do
    headers = Map.get(msg, :headers, %{})
    jetstream_ack = JetStreamAck.parse(reply_to)
    stream = configured_stream(state.config, jetstream_ack, subject)
    max_deliver = max_deliver_for(state.config, stream)

    broadway_event = %{
      data: body,
      metadata: %{
        # The subject the broker delivered on. Headers are publisher-supplied
        # and never change it: broker permissions are enforced on this subject.
        subject: subject,
        # The configured filter subject that delivered it: a bounded name for the destination,
        # where a delivered subject can embed a series key or a device address.
        destination_template: destination_template(stream),
        reply_to: reply_to,
        headers: headers,
        jetstream_ack: jetstream_ack,
        max_deliver: max_deliver,
        dead_letter_after: dead_letter_after(stream),
        received_at: DateTime.utc_now(),
        received_monotonic: System.monotonic_time()
      },
      ack_data: %{
        conn: state.conn,
        reply_to: reply_to,
        ack_fun: build_ack_fun(state.conn, reply_to),
        request_fun: build_request_fun(state.conn)
      }
    }

    state = %{
      state
      | pending_messages: :queue.in(broadway_event, state.pending_messages),
        pending_count: state.pending_count + 1
    }

    EventWriterTelemetry.emit_queue(state, :enqueue, subject)

    if state.demand > 0 do
      {messages, state} =
        state
        |> drain_pending_messages()
        |> maybe_request_pull_messages()

      {:noreply, messages, state}
    else
      {:noreply, [], state}
    end
  end

  # NAK an overflow message so the JetStream server holds it (within
  # max_ack_pending) instead of this process buffering it. Falls back silently
  # when there is no reply_to (core NATS).
  defp nak_overflow(conn, reply_to) when is_binary(reply_to) and reply_to != "" do
    safe_ack_publish(conn, reply_to, "-NAK")
  end

  defp nak_overflow(_conn, _reply_to), do: :ok

  # Emits an overflow telemetry signal, rate-limited to one log line per 1000
  # drops so a sustained backlog cannot itself flood the logs.
  defp maybe_warn_overflow(state) do
    dropped = state.dropped_overflow + 1

    :telemetry.execute(
      [:serviceradar, :event_writer, :producer, :overflow],
      %{count: 1},
      %{max_buffered: state.max_buffered}
    )

    if rem(dropped, 1_000) == 1 do
      Logger.warning("EventWriter producer buffer full; NAKing overflow to the server",
        max_buffered: state.max_buffered,
        dropped_total: dropped
      )
    end

    %{state | dropped_overflow: dropped}
  end

  defp connect(%Config{} = config) do
    with {:ok, conn, ref} <- ConsumerSetup.open(config.nats) do
      case setup_jetstream_consumers(conn, config) do
        {:ok, consumer_context} ->
          {:ok, conn, consumer_context}

        {:error, reason} ->
          ConsumerSetup.close(conn)
          Process.demonitor(ref, [:flush])
          {:error, reason}
      end
    end
  end

  @doc false
  def setup_jetstream_consumers(conn, config) do
    results =
      Enum.map(config.streams, fn stream -> {stream, setup_consumer(conn, config, stream)} end)

    finalize_consumer_setup(conn, config, results)
  catch
    :exit, reason ->
      ConsumerSetup.close(conn)
      {:error, {:connection_exit, reason}}
  end

  @doc false
  # Binds this replica to the durable of one configured stream. Used for the
  # initial bind of every stream and for the per-stream retry of one that is not
  # bound yet. Binding only reads the server: `ConsumerReconciler` creates the
  # durable, so a durable that does not exist yet is retried, never created here.
  def setup_consumer(conn, %Config{} = config, stream) do
    durable_name = ConsumerSetup.durable_name(config, stream)
    # Pull inbox stays unique per config entry (drain names differ from live)
    # and per subscription (see pull_subject/2).
    pull_subject = pull_subject(config.consumer_name, stream.name)

    default_pull_batch_size =
      config.consumer_pull_batch_size || Config.default_consumer_pull_batch_size()

    pull_batch_size = Map.get(stream, :consumer_pull_batch_size, default_pull_batch_size)

    with {:ok, bound} <- JetstreamConsumer.bind_durable(conn, bind_opts(stream, durable_name)),
         :ok <- ConsumerSetup.validate_resolved_stream(stream, bound.stream_name),
         {:ok, sid} <- Gnat.sub(conn, self(), pull_subject) do
      Logger.info("EventWriter JetStream consumer bound",
        stream: bound.stream_name,
        durable: durable_name,
        filter_subject: stream.subject,
        pull_subject: pull_subject,
        pull_batch_size: pull_batch_size,
        sid: sid
      )

      {:ok,
       %{
         stream: bound.stream_name,
         durable: durable_name,
         sid: sid,
         subject: stream.subject,
         pull_subject: pull_subject,
         pull_batch_size: pull_batch_size
       }}
    else
      {:error, reason} ->
        {:error, {stream.name, reason}}
    end
  catch
    # An unlinked transport can disappear between an API call and its reply.
    # Treat that expected exit like other bind failures and retry.
    :exit, reason -> {:error, {stream.name, {:connection_exit, reason}}}
  end

  defp bind_opts(stream, durable_name) do
    [
      stream_name: Config.jetstream_stream_name(stream),
      consumer_name: durable_name,
      filter_subject: stream.subject,
      allow_stream_fallback: ConsumerSetup.allow_stream_fallback?(stream)
    ]
  end

  defp finalize_consumer_setup(conn, %Config{} = config, results) when is_list(results) do
    expected_count = length(config.streams)

    consumers = for {_stream, {:ok, consumer}} <- results, do: consumer

    # A `best_effort` stream is a backlog drain, not part of the live pipeline.
    # Failing one must not unsubscribe the healthy consumers and re-arm the
    # whole connection on every reconnect: on a deployment whose `events`
    # stream never carried a given flow subject, that turned a cosmetic mismatch
    # into a permanent flow-ingestion outage.
    {optional_failures, failures} =
      results
      |> Enum.filter(&match?({_stream, {:error, _}}, &1))
      |> Enum.split_with(fn {stream, _} -> Map.get(stream, :best_effort, false) end)

    Enum.each(optional_failures, fn {stream, {:error, reason}} ->
      log_consumer_setup_failure(:best_effort, config, stream, reason)
    end)

    {not_ready_failures, hard_failures} =
      Enum.split_with(failures, fn {_stream, {:error, reason}} ->
        ConsumerSetup.not_ready_reason?(reason)
      end)

    startup_bound_ms = Config.startup_wait_bound_ms(config)

    # A transient bind failure is logged where its attempt is known (`track_failed_streams/2`,
    # `record_connect_failure/2`): a warning until it outlasts its bound.
    Enum.each(hard_failures, fn {stream, {:error, reason}} ->
      if !ConsumerSetup.transient_reason?(reason),
        do: log_consumer_setup_failure(:required, config, stream, reason)
    end)

    if startup_bound_ms <= 0 do
      Enum.each(not_ready_failures, fn {stream, {:error, reason}} ->
        log_consumer_setup_failure(:required, config, stream, reason)
      end)
    end

    required_ok? =
      Enum.any?(results, fn {stream, result} ->
        match?({:ok, _}, result) and not Map.get(stream, :best_effort, false)
      end)

    waiting_for_ready? = not_ready_failures != []

    cond do
      expected_count == 0 ->
        ConsumerSetup.close(conn)
        {:error, :no_streams_configured}

      failures != [] and not required_ok? and not waiting_for_ready? ->
        # No required consumer came up and none is merely waiting on stream or
        # durable creation, which points at the connection or the server rather
        # than one stream: close the connection so leaked inbox subscriptions
        # cannot duplicate replies, and reconnect.
        Enum.each(consumers, fn c -> safe_unsub(conn, c.sid) end)
        ConsumerSetup.close(conn)

        {:error,
         {:consumer_setup_failed,
          Enum.map(failures, fn {stream, {:error, reason}} -> {stream, reason} end)}}

      true ->
        # Either at least one required consumer came up, or the connection is
        # healthy and the remaining streams are waiting for ConsumerReconciler
        # to create their stream and durable in order. Keep the connection open
        # and retry each pending stream on its own.
        pull_subjects = MapSet.new(consumers, & &1.pull_subject)
        sid_to_pull = Map.new(consumers, fn c -> {c.sid, c.pull_subject} end)

        {:ok,
         %{
           conn: conn,
           consumer_name: config.consumer_name,
           consumers: consumers,
           pull_subjects: pull_subjects,
           sid_to_pull_subject: sid_to_pull,
           failed_streams:
             Enum.map(failures, fn {stream, {:error, reason}} -> {stream, reason} end)
         }}
    end
  end

  defp log_consumer_setup_failure(classification, config, stream, reason) do
    {diagnostic, metadata} = ConsumerSetup.describe_failure(config, stream, reason)

    case classification do
      :best_effort ->
        Logger.warning(
          "EventWriter skipping best-effort drain consumer " <> diagnostic,
          metadata
        )

      :required ->
        Logger.error("EventWriter could not bind durable consumer " <> diagnostic, metadata)
    end
  end

  # Bind health is transition-based and survives reconnects: `degraded_streams`
  # maps a stream to its consecutive failed bind attempts and is only cleared
  # when the stream binds, so a reconnect neither repeats a failure transition
  # nor leaves a recovered stream reported as failing. Every replica reports
  # its own bind through telemetry; the deployment-wide stream health event is
  # the reconciler's (see `ServiceRadar.EventWriter.StreamHealth`).
  @doc false
  def track_failed_streams(state, failed) do
    now_ms = System.monotonic_time(:millisecond)
    startup_bound_ms = Config.startup_wait_bound_ms(state.config)
    failed_names = MapSet.new(failed, fn {stream, _reason} -> Map.fetch!(stream, :name) end)

    state =
      state.degraded_streams
      |> Map.keys()
      |> Enum.reject(&MapSet.member?(failed_names, &1))
      |> Enum.reduce(state, &record_stream_recovered(&2, &1))

    Enum.reduce(failed, state, fn {stream, reason}, acc ->
      name = Map.fetch!(stream, :name)
      {acc, attempt} = record_stream_failed(acc, name, reason)

      error_logged? =
        if ConsumerSetup.transient_reason?(reason),
          do: log_transient_bind_failure(acc.config, stream, reason, attempt) == :error,
          else: not ConsumerSetup.not_ready_reason?(reason) or startup_bound_ms <= 0

      entry = %{
        stream: stream,
        attempt: attempt,
        reason: reason,
        waiting_since_ms: now_ms,
        error_logged?: error_logged?
      }

      delay = consumer_retry_delay(acc.config, entry, now_ms)
      schedule_consumer_retry(acc.conn, name, delay)
      %{acc | failed_streams: Map.put(acc.failed_streams, name, entry)}
    end)
  end

  @doc false
  def record_connect_failure(state, {:consumer_setup_failed, failures}) do
    state =
      Enum.reduce(failures, state, fn {stream, reason}, acc ->
        {acc, attempt} = record_stream_failed(acc, Map.fetch!(stream, :name), reason)

        if ConsumerSetup.transient_reason?(reason),
          do: log_transient_bind_failure(acc.config, stream, reason, attempt)

        acc
      end)

    %{state | setup_failures: state.setup_failures + 1}
  end

  def record_connect_failure(state, _reason),
    do: %{state | setup_failures: state.setup_failures + 1}

  defp record_stream_failed(state, name, reason) do
    attempt = Map.get(state.degraded_streams, name, 0) + 1

    :telemetry.execute(
      [:serviceradar, :event_writer, :consumer_bind, :failed],
      %{count: 1, attempt: attempt},
      %{stream: name, reason: inspect(reason), producer: producer_label(state)}
    )

    {%{state | degraded_streams: Map.put(state.degraded_streams, name, attempt)}, attempt}
  end

  defp record_stream_recovered(state, name) do
    case Map.pop(state.degraded_streams, name) do
      {nil, _degraded} ->
        state

      {attempts, degraded} ->
        :telemetry.execute(
          [:serviceradar, :event_writer, :consumer_bind, :recovered],
          %{count: 1, attempts: attempts},
          %{stream: name, producer: producer_label(state)}
        )

        %{state | degraded_streams: degraded}
    end
  end

  defp producer_label(%{config: %Config{producer_name: name}}) when not is_nil(name), do: name
  defp producer_label(_state), do: __MODULE__

  defp retry_failed_consumer(state, name, %{stream: stream} = entry) do
    case setup_consumer(state.conn, state.config, stream) do
      {:ok, consumer} ->
        Logger.info("EventWriter consumer bound after retry",
          consumer: name,
          failed_attempts: entry.attempt
        )

        state = record_stream_recovered(state, name)
        failed_streams = Map.delete(state.failed_streams, name)

        state
        |> Map.put(:failed_streams, failed_streams)
        |> add_consumer(consumer)
        |> request_pull_messages()

      {:error, reason} ->
        now_ms = System.monotonic_time(:millisecond)
        {state, next} = record_stream_failed(state, name, reason)
        entry = next_failed_entry(entry, next, reason, now_ms)
        delay = consumer_retry_delay(state.config, entry, now_ms)
        entry = maybe_log_consumer_retry_failure(state.config, name, entry, delay, now_ms)

        schedule_consumer_retry(state.conn, name, delay)
        %{state | failed_streams: Map.put(state.failed_streams, name, entry)}
    end
  end

  defp next_failed_entry(entry, next_attempt, reason, now_ms) do
    entry
    |> Map.put(:attempt, next_attempt)
    |> Map.put(:reason, reason)
    |> Map.put_new(:waiting_since_ms, now_ms)
    |> Map.put_new(:error_logged?, false)
  end

  defp consumer_retry_delay(config, entry, now_ms) do
    attempt = Map.get(entry, :attempt, 1)
    waiting_since_ms = Map.get(entry, :waiting_since_ms, now_ms)
    bound_ms = Config.startup_wait_bound_ms(config)
    remaining_ms = bound_ms - max(now_ms - waiting_since_ms, 0)

    if ConsumerSetup.not_ready_reason?(Map.get(entry, :reason)) and remaining_ms > 0 do
      ConsumerSetup.startup_retry_delay(attempt, remaining_ms)
    else
      ConsumerSetup.retry_delay(attempt)
    end
  end

  defp maybe_log_consumer_retry_failure(config, name, entry, delay, now_ms) do
    reason = Map.get(entry, :reason)
    waiting_since_ms = Map.get(entry, :waiting_since_ms, now_ms)
    bound_ms = Config.startup_wait_bound_ms(config)
    within_startup_bound? = now_ms - waiting_since_ms < bound_ms

    cond do
      ConsumerSetup.not_ready_reason?(reason) and within_startup_bound? ->
        entry

      ConsumerSetup.transient_reason?(reason) and not Map.get(entry, :error_logged?, false) ->
        level = log_transient_bind_failure(config, entry.stream, reason, entry.attempt)
        Map.put(entry, :error_logged?, level == :error)

      not Map.get(entry, :error_logged?, false) ->
        log_consumer_setup_failure(:required, config, entry.stream, unwrap_stream_reason(reason))
        Map.put(entry, :error_logged?, true)

      true ->
        log_bind_still_failing(name, entry.attempt, delay, reason)
        entry
    end
  end

  defp log_bind_still_failing(name, attempt, delay, reason) do
    Logger.warning("EventWriter consumer bind still failing; retrying this stream only",
      consumer: name,
      attempt: attempt,
      retry_in_ms: delay,
      reason: inspect(reason)
    )
  end

  # A transient NATS condition (`ConsumerSetup.transient_reason?/1`) is a warning until the
  # stream's failed attempts outlast its bound. The attempt that crosses it is an error and is
  # reported; later attempts, including those after a reconnect, are warnings again.
  defp log_transient_bind_failure(config, stream, reason, attempt) do
    reason = unwrap_stream_reason(reason)

    cond do
      ConsumerSetup.transient_within_bound?(attempt) ->
        {diagnostic, metadata} = ConsumerSetup.describe_failure(config, stream, reason)

        Logger.warning(
          "EventWriter could not bind durable consumer while NATS restarts or moves a leader; " <>
            "retrying " <> diagnostic,
          [{:attempt, attempt} | metadata]
        )

        :warning

      ConsumerSetup.transient_bound_crossed?(attempt) ->
        ConsumerSetup.report_transient_bound_exceeded(Map.fetch!(stream, :name), attempt, reason)
        log_consumer_setup_failure(:required, config, stream, reason)
        :error

      true ->
        name = Map.fetch!(stream, :name)
        log_bind_still_failing(name, attempt, ConsumerSetup.retry_delay(attempt), reason)
        :warning
    end
  end

  defp unwrap_stream_reason({stream_name, reason}) when is_binary(stream_name), do: reason
  defp unwrap_stream_reason(reason), do: reason

  defp add_consumer(%{consumer_context: context} = state, consumer) do
    context = %{
      context
      | consumers: context.consumers ++ [consumer],
        pull_subjects: MapSet.put(context.pull_subjects, consumer.pull_subject),
        sid_to_pull_subject:
          Map.put(context.sid_to_pull_subject, consumer.sid, consumer.pull_subject)
    }

    %{
      state
      | consumer_context: context,
        pull_subjects: context.pull_subjects,
        sid_to_pull_subject: context.sid_to_pull_subject
    }
  end

  defp schedule_consumer_retry(conn, name, delay) when is_integer(delay) and delay > 0 do
    Process.send_after(
      self(),
      {:retry_consumer, conn, name},
      delay
    )
  end

  defp schedule_reconnect_after_down(conn, reason, setup_failures) do
    {outcome, setup_failures, delay} =
      ConsumerSetup.reconnect_after_down(conn, reason, setup_failures)

    case outcome do
      :planned ->
        Logger.debug("EventWriter NATS session grant expired; reconnecting to re-authenticate")

      :failed ->
        Logger.warning("NATS connection process died: #{inspect(reason)}")
    end

    Process.send_after(self(), :connect, delay)
    {setup_failures, delay}
  end

  @doc false
  # Bound transport and setup retries alike. The consecutive failure counter
  # resets only after a successful connection with usable consumers.
  def reconnect_delay(_reason, setup_failures),
    do: ConsumerSetup.retry_delay(max(setup_failures, 1))

  defp safe_unsub(conn, sid) when is_integer(sid) do
    Gnat.unsub(conn, sid)
  rescue
    _ -> :ok
  catch
    _, _ -> :ok
  end

  defp safe_unsub(_conn, _sid), do: :ok

  # Drains up to `demand` buffered messages, preserving FIFO order.
  # `pending_count` is kept in sync so the overflow guard never needs an O(n)
  # length/1.
  defp drain_pending_messages(%{demand: demand, pending_count: pending_count} = state)
       when demand <= 0 or pending_count == 0 do
    {[], state}
  end

  defp drain_pending_messages(state) do
    take = min(state.demand, state.pending_count)
    {to_send, remaining_queue} = queue_take(state.pending_messages, take, [])

    {to_send,
     %{
       state
       | pending_messages: remaining_queue,
         pending_count: state.pending_count - take,
         demand: state.demand - take
     }}
  end

  defp maybe_request_pull_messages({messages, state}) do
    {messages, request_pull_messages(state)}
  end

  defp request_pull_messages(%{connected: false} = state), do: state

  defp request_pull_messages(%{demand: demand} = state)
       when not is_integer(demand) or demand <= 0, do: state

  defp request_pull_messages(%{consumer_context: %{consumers: consumers}} = state) do
    budget =
      state.demand
      |> min(state.max_buffered - state.pending_count - state.pull_inflight)
      |> max(0)

    per_consumer_budget = fair_consumer_budget(budget, length(consumers))
    rotation = pull_rotation(state, length(consumers))

    # Start each tick one consumer further along. When the budget cannot give
    # every consumer a share, the consumers left without one change from tick
    # to tick instead of always being the tail of the list.
    {head, tail} = Enum.split(consumers, rotation)

    {requested, requested_by_subject, _remaining_budget} =
      Enum.reduce_while(tail ++ head, {0, [], budget}, fn consumer,
                                                          {requested, requested_by_subject,
                                                           remaining} ->
        # One outstanding pull per reply subject at a time so long-poll
        # accounting cannot stack overlapping batch budgets.
        outstanding = Map.get(state.pull_inflight_by_subject, consumer.pull_subject, 0)

        batch_size =
          if outstanding > 0 do
            0
          else
            remaining
            |> min(per_consumer_budget)
            |> pull_request_batch_size(consumer.pull_batch_size)
          end

        if batch_size <= 0 do
          {:cont, {requested, requested_by_subject, remaining}}
        else
          request_next_messages(state.conn, consumer, batch_size, state)

          {:cont,
           {requested + batch_size, [{consumer.pull_subject, batch_size} | requested_by_subject],
            remaining - batch_size}}
        end
      end)

    if requested > 0 do
      EventWriterTelemetry.emit_pull_request(requested, state, %{
        consumer_count: length(consumers)
      })
    end

    record_pull_inflight(
      %{
        state
        | pull_inflight: state.pull_inflight + requested,
          pull_rotation: rotation + 1
      },
      requested_by_subject
    )
  end

  defp request_pull_messages(state), do: state

  @doc false
  @spec pull_request_batch_size(non_neg_integer(), pos_integer() | nil) :: non_neg_integer()
  def pull_request_batch_size(available, _pull_batch_size) when available <= 0, do: 0

  def pull_request_batch_size(available, pull_batch_size)
      when is_integer(pull_batch_size) and pull_batch_size > 0 do
    min(available, pull_batch_size)
  end

  def pull_request_batch_size(available, _pull_batch_size) do
    min(available, Config.default_consumer_pull_batch_size())
  end

  # Floor division leaves a share for every consumer when budget >= count.
  # Ceiling division can exhaust the budget before reaching the tail. When
  # budget < count, the minimum share of one relies on rotation for fairness.
  defp fair_consumer_budget(_budget, consumer_count) when consumer_count <= 0, do: 0
  defp fair_consumer_budget(budget, _consumer_count) when budget <= 0, do: 0
  defp fair_consumer_budget(budget, consumer_count), do: max(1, div(budget, consumer_count))

  defp pull_rotation(_state, consumer_count) when consumer_count <= 0, do: 0

  defp pull_rotation(%{pull_rotation: rotation}, consumer_count) when is_integer(rotation),
    do: rem(rotation, consumer_count)

  defp pull_rotation(_state, _consumer_count), do: 0

  defp queue_take(queue, 0, acc), do: {Enum.reverse(acc), queue}

  defp queue_take(queue, remaining, acc) do
    case :queue.out(queue) do
      {{:value, value}, queue} -> queue_take(queue, remaining - 1, [value | acc])
      {:empty, queue} -> {Enum.reverse(acc), queue}
    end
  end

  defp schedule_fetch(%{config: %Config{pull_expires_ns: expires}} = _state)
       when is_integer(expires) and expires > 0 do
    Process.send_after(self(), :fetch, @long_poll_idle_interval)
  end

  defp schedule_fetch(_state) do
    Process.send_after(self(), :fetch, @fetch_interval)
  end

  defp pull_status_message?(%{body: body, topic: topic}, state) do
    body == "" and MapSet.member?(pull_subjects(state), topic)
  end

  defp pull_subjects(%{consumer_context: %{pull_subjects: pull_subjects}}), do: pull_subjects
  defp pull_subjects(%{pull_subjects: pull_subjects}), do: pull_subjects
  defp pull_subjects(_state), do: MapSet.new()

  defp request_next_messages(conn, consumer, batch_size, state) do
    opts =
      case pull_expires_ns(state) do
        expires when is_integer(expires) and expires > 0 ->
          # Demand-gated long-poll: JetStream holds the request until messages
          # arrive or expires elapses (empty status body), instead of no_wait churn.
          [batch: batch_size, expires: expires]

        _ ->
          [batch: batch_size, no_wait: true]
      end

    JetstreamConsumerApi.request_next_message(
      conn,
      consumer.stream,
      consumer.durable,
      consumer.pull_subject,
      nil,
      opts
    )
  catch
    :exit, reason -> {:error, {:connection_exit, reason}}
  end

  defp pull_expires_ns(%{config: %Config{pull_expires_ns: expires}})
       when is_integer(expires) and expires > 0, do: expires

  defp pull_expires_ns(_state), do: 0

  defp long_poll_mode?(state), do: pull_expires_ns(state) > 0

  # Data msgs use original subject on :topic; resolve pull inbox via Gnat :sid.
  defp pull_key_for_msg(%{sid: sid, topic: topic}, %{sid_to_pull_subject: map})
       when is_integer(sid) and is_map(map) and map_size(map) > 0 do
    Map.get(map, sid, topic)
  end

  defp pull_key_for_msg(%{topic: topic}, state) do
    # Status/empty replies use the pull inbox topic; unit tests omit :sid.
    if MapSet.member?(pull_subjects(state), topic) do
      topic
    else
      # Fall back: if only one consumer is outstanding, use its pull subject.
      case Map.keys(state.pull_inflight_by_subject || %{}) do
        [only] -> only
        _ -> topic
      end
    end
  end

  defp record_pull_inflight(state, []), do: state

  defp record_pull_inflight(state, requested_by_subject) do
    now_ms = System.monotonic_time(:millisecond)

    by_subject =
      Enum.reduce(requested_by_subject, state.pull_inflight_by_subject, fn {pull_subject,
                                                                            batch_size},
                                                                           acc ->
        Map.update(acc, pull_subject, batch_size, &(&1 + batch_size))
      end)

    started_at =
      Enum.reduce(
        requested_by_subject,
        pull_inflight_started_at(state),
        fn {pull_subject, _batch_size}, acc ->
          Map.put_new(acc, pull_subject, now_ms)
        end
      )

    %{state | pull_inflight_by_subject: by_subject, pull_inflight_started_at: started_at}
  end

  # Decrement both the global counter and the per-pull-subject remaining budget
  # so long-poll accounting cannot double-subtract on a later status clear.
  defp decrement_pull_inflight(state, pull_subject) when is_binary(pull_subject) do
    remaining = Map.get(state.pull_inflight_by_subject, pull_subject, 0)

    {by_subject, started_at, last_msg_at} =
      if remaining <= 1 do
        {Map.delete(state.pull_inflight_by_subject, pull_subject),
         Map.delete(pull_inflight_started_at(state), pull_subject),
         Map.delete(pull_inflight_last_msg_at(state), pull_subject)}
      else
        {Map.put(state.pull_inflight_by_subject, pull_subject, remaining - 1),
         pull_inflight_started_at(state),
         Map.put(
           pull_inflight_last_msg_at(state),
           pull_subject,
           System.monotonic_time(:millisecond)
         )}
      end

    %{
      state
      | pull_inflight: max(state.pull_inflight - 1, 0),
        pull_inflight_by_subject: by_subject,
        pull_inflight_started_at: started_at,
        pull_inflight_last_msg_at: last_msg_at
    }
  end

  defp clear_pull_inflight(state, pull_subject) do
    {cleared, by_subject} = Map.pop(state.pull_inflight_by_subject, pull_subject, 0)

    %{
      state
      | pull_inflight: max(state.pull_inflight - cleared, 0),
        pull_inflight_by_subject: by_subject,
        pull_inflight_started_at: Map.delete(pull_inflight_started_at(state), pull_subject),
        pull_inflight_last_msg_at: Map.delete(pull_inflight_last_msg_at(state), pull_subject)
    }
  end

  defp pull_inflight_started_at(%{pull_inflight_started_at: started}) when is_map(started),
    do: started

  defp pull_inflight_started_at(_state), do: %{}

  defp pull_inflight_last_msg_at(%{pull_inflight_last_msg_at: last_msg}) when is_map(last_msg),
    do: last_msg

  defp pull_inflight_last_msg_at(_state), do: %{}

  # A JetStream stall or RAFT re-election leaves every consumer's pull
  # unanswered at once, so the pulls expired in one sweep share one warning
  # instead of logging a line per consumer at the same instant.
  defp expire_stale_pulls(state, now_ms) when is_integer(now_ms) do
    timeout_ms = stale_pull_timeout_ms(state.config)
    long_poll? = long_poll_mode?(state)
    last_msg_by_subject = pull_inflight_last_msg_at(state)

    {state, expired} =
      state
      |> pull_inflight_started_at()
      |> Enum.reduce({state, []}, fn {pull_subject, started_at}, {acc, expired} ->
        age_ms = now_ms - started_at
        remaining = Map.get(acc.pull_inflight_by_subject, pull_subject, 0)
        last_msg_ms = Map.get(last_msg_by_subject, pull_subject)

        cond do
          remaining > 0 and not long_poll? and is_integer(last_msg_ms) and
              now_ms - last_msg_ms >= @no_wait_partial_settle_ms ->
            {clear_pull_inflight(acc, pull_subject), expired}

          remaining > 0 and age_ms > timeout_ms ->
            EventWriterTelemetry.emit_stale_pull(remaining, age_ms, pull_subject)

            {clear_pull_inflight(acc, pull_subject),
             [{pull_subject, remaining, age_ms} | expired]}

          true ->
            {acc, expired}
        end
      end)

    log_expired_pulls(expired, timeout_ms)
    state
  end

  defp log_expired_pulls([], _timeout_ms), do: :ok

  defp log_expired_pulls(expired, timeout_ms) do
    Logger.warning(
      "EventWriter dropping stale JetStream pull inflight; re-arming #{length(expired)} consumer(s)",
      pull_subjects: expired |> Enum.map(&elem(&1, 0)) |> Enum.sort(),
      expired_inflight: expired |> Enum.map(&elem(&1, 1)) |> Enum.sum(),
      max_age_ms: expired |> Enum.map(&elem(&1, 2)) |> Enum.max(),
      timeout_ms: timeout_ms
    )
  end

  defp build_ack_fun(conn, reply_to) when is_binary(reply_to) and reply_to != "" do
    fn
      :ack ->
        # For JetStream, acknowledge by sending +ACK to the reply subject
        safe_ack_publish(conn, reply_to, "+ACK")

      :nack ->
        # Send -NAK to trigger redelivery
        safe_ack_publish(conn, reply_to, "-NAK")

      {:nack, delay_ms} when is_integer(delay_ms) and delay_ms > 0 ->
        safe_ack_publish(conn, reply_to, "-NAK #{Jason.encode!(%{delay: delay_ms * 1_000_000})}")

      :term ->
        # Terminal ACK prevents JetStream from redelivering a known poison message.
        safe_ack_publish(conn, reply_to, "+TERM")
    end
  end

  defp build_ack_fun(_conn, _reply_to) do
    # No reply_to means we can't ack (core NATS, not JetStream)
    fn _ -> :ok end
  end

  # A request on this producer's own connection, for a publish an acknowledgement
  # depends on (`ServiceRadar.EventWriter.EdgeRecordDeadLetter`): the dead-letter
  # copy and the source ack then share one connection and one NATS identity.
  defp build_request_fun(conn) do
    fn subject, body, opts -> Gnat.request(resolve_conn_ref(conn), subject, body, opts) end
  end

  defp safe_ack_publish(conn, reply_to, payload) when is_binary(reply_to) and reply_to != "" do
    conn_ref = resolve_conn_ref(conn)

    cond do
      is_nil(conn_ref) ->
        {:error, :nats_connection_not_available}

      is_pid(conn_ref) and not Process.alive?(conn_ref) ->
        {:error, :nats_connection_not_alive}

      true ->
        try do
          Gnat.pub(conn_ref, reply_to, payload)
        rescue
          error ->
            {:error, error}
        catch
          :exit, reason ->
            {:error, {:exit, reason}}

          kind, reason ->
            {:error, {kind, reason}}
        end
    end
  end

  defp safe_ack_publish(_conn, _reply_to, _payload), do: {:error, :invalid_ack_payload}

  defp resolve_conn_ref(conn) when is_pid(conn), do: conn

  defp resolve_conn_ref(conn) when is_atom(conn) do
    Process.whereis(conn)
  end

  defp resolve_conn_ref(conn), do: conn

  # The inbox ends in a token unique to this subscription. JetStream hands each
  # message of a durable to one pull request, but it publishes that message to
  # the request's reply subject, and core NATS delivers a subject to every
  # subscriber. A name derived only from the consumer and stream is the same in
  # every EventWriter instance, so two of them bound to one durable (a rolling
  # deploy, or a coordinator hand-off that left the old owner running) would
  # each receive every message the other pulled, and process each batch twice.
  defp pull_subject(base, stream_name) do
    suffix =
      stream_name
      |> String.downcase()
      |> String.replace(~r/[^a-z0-9]+/, "_")
      |> String.trim("_")

    token = 8 |> :crypto.strong_rand_bytes() |> Base.encode16(case: :lower)

    "_INBOX.serviceradar.event_writer.pull.#{base}.#{suffix}.#{token}"
  end

  defp configured_stream(%Config{} = config, jetstream_ack, subject) do
    Enum.find(config.streams, &stream_matches_message?(&1, jetstream_ack, subject))
  end

  defp destination_template(%{subject: filter}) when is_binary(filter), do: filter
  defp destination_template(_stream), do: nil

  defp max_deliver_for(%Config{} = config, stream) do
    case stream do
      %{consumer_max_deliver: max_deliver}
      when is_integer(max_deliver) and (max_deliver == -1 or max_deliver > 0) ->
        max_deliver

      _ ->
        config.max_deliver || Config.default_max_deliver()
    end
  end

  defp dead_letter_after(%{dead_letter_after_deliveries: deliveries})
       when is_integer(deliveries) and deliveries > 0,
       do: deliveries

  defp dead_letter_after(_stream), do: nil

  defp stream_matches_message?(stream, %{stream: ack_stream}, subject)
       when is_binary(ack_stream) do
    stream_name = Map.get(stream, :stream_name) || Map.get(stream, :name)
    subject_filter = Map.get(stream, :subject)

    is_binary(stream_name) and stream_name == ack_stream and
      (not is_binary(subject) or subject_covers?(subject_filter, subject))
  end

  defp stream_matches_message?(stream, _ack, subject) when is_binary(subject) do
    stream
    |> Map.get(:subject)
    |> subject_covers?(subject)
  end

  defp stream_matches_message?(_stream, _ack, _subject), do: false

  defp subject_covers?(candidate, subject) when is_binary(candidate) and is_binary(subject) do
    covers_tokens?(String.split(candidate, "."), String.split(subject, "."))
  end

  defp subject_covers?(_candidate, _subject), do: false

  defp covers_tokens?([""], []), do: true
  defp covers_tokens?([">"], [_subject | _subject_rest]), do: true
  defp covers_tokens?([">"], []), do: false
  defp covers_tokens?([], []), do: true
  defp covers_tokens?([], _subject_tokens), do: false
  defp covers_tokens?(_candidate_tokens, []), do: false

  defp covers_tokens?(["*" | candidate_rest], [_subject | subject_rest]) do
    covers_tokens?(candidate_rest, subject_rest)
  end

  defp covers_tokens?([candidate | candidate_rest], [candidate | subject_rest]) do
    covers_tokens?(candidate_rest, subject_rest)
  end

  defp covers_tokens?(_candidate_tokens, _subject_tokens), do: false
end
