defmodule ServiceRadar.EventWriter.Pipeline do
  @moduledoc """
  Broadway pipeline for processing NATS JetStream messages.

  Each pipeline consumes the JetStream durables of one consumer group (see
  `consumer_pipelines/2`), batches their messages, and writes them through the
  processor of each batcher.

  ## Demand isolation

  Broadway hands processor output to batchers through
  `GenStage.PartitionDispatcher`, which spends upstream demand on events for
  any partition. Events for a batcher that has stopped asking queue in that
  partition, and their demand returns only when it drains. One stalled batcher
  therefore takes the demand of every stream that shares its pipeline: a
  republish that never got a PubAck once left the producer of a shared pipeline
  asking for nothing, and every other durable's messages aged out of their
  streams unread. Every consumer group is therefore its own pipeline, with its
  own producer, processors and batchers, and a stall stays inside the group
  that has it.

  ## Message Flow

  1. Producer fetches messages from NATS JetStream
  2. Messages are routed to batchers based on subject pattern
  3. Bulk batches flush at `batch_size` or `batch_timeout`. Messages on
     `exposure.snapshots.>` flush immediately under a separate batch key,
     leaving delivery recovery copies in the bulk batch.
  4. Processors transform and insert batches into database
  5. Messages are acknowledged on success, NACK'd on failure

  ## Back-pressure

  Broadway provides automatic back-pressure handling. If the database
  cannot keep up with incoming messages, the producer will slow down
  fetching from NATS JetStream.
  """

  use Broadway

  alias Broadway.Message
  alias ServiceRadar.Analytics.StarRocks.Destination
  alias ServiceRadar.Analytics.StarRocks.StreamLoad
  alias ServiceRadar.EventWriter.Config
  alias ServiceRadar.EventWriter.EdgeRecordDeadLetter
  alias ServiceRadar.EventWriter.EdgeRecordDeferredError
  alias ServiceRadar.EventWriter.EdgeRecordRefusedError
  alias ServiceRadar.EventWriter.EdgeRecordTransientError
  alias ServiceRadar.EventWriter.JetStreamAck
  alias ServiceRadar.EventWriter.LogRateLimit
  alias ServiceRadar.EventWriter.Processors.AnalyticsSignals
  alias ServiceRadar.EventWriter.Processors.AxisMqttEvents
  alias ServiceRadar.EventWriter.Processors.BmpRouterState
  alias ServiceRadar.EventWriter.Processors.Default
  alias ServiceRadar.EventWriter.Processors.EdgeRecord
  alias ServiceRadar.EventWriter.Processors.Events
  alias ServiceRadar.EventWriter.Processors.Flows
  alias ServiceRadar.EventWriter.Processors.Metrics
  alias ServiceRadar.EventWriter.Processors.PowerDNS
  alias ServiceRadar.EventWriter.Processors.Telemetry
  alias ServiceRadar.EventWriter.Telemetry, as: EventWriterTelemetry
  alias ServiceRadar.EventWriter.TerminalMessageError
  alias ServiceRadar.EventWriter.TransientMessageError
  alias ServiceRadar.NATS.PublishDeniedError
  alias ServiceRadar.Otel
  alias ServiceRadar.Otel.Propagation

  require Logger

  # Maximum number of upstream trace contexts linked onto a batch span.
  @max_batch_links 8
  @transient_log_interval_ms 60_000
  @tracer_cache_key {__MODULE__, :batch_tracer}

  @doc """
  Starts the Broadway pipeline.

  Options:
  - `:name` — Broadway process name (default `__MODULE__`). Every consumer group
    runs under its own name from `consumer_pipelines/2`, so no two groups share
    GenStage demand.
  """
  def start_link(%Config{} = config, opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)

    Broadway.start_link(__MODULE__,
      name: name,
      producer: [
        module: {ServiceRadar.EventWriter.Producer, config},
        transformer: {__MODULE__, :transform, []},
        concurrency: 1
      ],
      processors: [
        default: [concurrency: processor_concurrency(config)]
      ],
      batchers: build_batchers(config)
    )
  end

  def child_spec({%Config{} = config, opts}) when is_list(opts) do
    name = Keyword.get(opts, :name, __MODULE__)

    %{
      id: name,
      start: {__MODULE__, :start_link, [config, opts]},
      type: :supervisor,
      restart: :permanent,
      shutdown: 10_000
    }
  end

  def child_spec(%Config{} = config) do
    child_spec({config, []})
  end

  @doc """
  The pipelines that consume `config`'s streams: `{name, config}` for each consumer group, in
  the order the groups first appear in `config.streams`. Each name is `prefix` followed by the
  group's home batcher (`ServiceRadar.EventWriter.Pipeline.Metrics`), and each config holds
  only that group's streams.

  A group is the streams whose filter subject routes to the same batcher (`home_batcher/1`).
  Nearly every stream is a group of its own. Streams that share a batcher (every raw-flow
  consumer lands on `:flows_raw`, live and drain alike) stay together: split up, each would
  bring its own active copy of that batcher, multiplying its processor's write concurrency, and
  a stall in that batcher would stop all of them anyway.

  The configured `processor_concurrency` is the total for `config`, divided evenly between the
  groups, at least one each. Processors only route a message to its batcher. The database and
  warehouse writes run in the batch processors, one per batcher as before, and only a group's
  own pipeline delivers messages to its batcher, so the split adds no write concurrency.
  """
  @spec consumer_pipelines(Config.t(), module()) :: [{module(), Config.t()}]
  def consumer_pipelines(%Config{streams: streams} = config, prefix)
      when is_list(streams) and is_atom(prefix) do
    batchers = streams |> Enum.map(&home_batcher/1) |> Enum.uniq()
    concurrency = max(div(processor_concurrency(config), max(length(batchers), 1)), 1)

    Enum.map(batchers, fn batcher ->
      name = pipeline_name(prefix, batcher)

      {name,
       %{
         config
         | streams: Enum.filter(streams, &(home_batcher(&1) == batcher)),
           producer_name: name,
           processor_concurrency: concurrency
       }}
    end)
  end

  def consumer_pipelines(%Config{}, _prefix), do: []

  @doc """
  The batcher a stream's own filter subject routes to, which names the stream's consumer group
  in `consumer_pipelines/2`. Routing matches subject prefixes, and the literal tokens leading a
  filter subject prefix every subject it delivers, so the stream's messages land here unless a
  narrower rule claims them (`events.>` delivers `events.flow.attribution` to
  `:flow_attribution`). Every pipeline builds every batcher, so such a message still has its
  batcher in its own group's pipeline.
  """
  @spec home_batcher(map()) :: atom()
  def home_batcher(%{subject: subject}) when is_binary(subject), do: determine_batcher(subject)
  def home_batcher(_stream), do: :default

  # Batcher names are compile-time literals in `batcher_rules/0`, so the pipeline names this
  # creates are a bounded set.
  defp pipeline_name(prefix, batcher),
    do: Module.concat(prefix, batcher |> Atom.to_string() |> Macro.camelize())

  # Processor concurrency was 4 in the Go->Elixir migration, which under-utilized
  # the pipeline. Raised to a configurable default (Config.processor_concurrency,
  # default 10). `consumer_pipelines/2` divides it between the consumer groups. The
  # producer's bounded in-flight keeps this from translating into unbounded memory.
  defp processor_concurrency(%Config{processor_concurrency: concurrency})
       when is_integer(concurrency) and concurrency > 0, do: concurrency

  defp processor_concurrency(%Config{}), do: Config.default_processor_concurrency()

  @doc """
  Transforms messages from the producer into Broadway messages.
  """
  def transform(event, _opts) do
    %Message{
      data: event.data,
      metadata: event.metadata,
      acknowledger: {__MODULE__, :ack_ref, event.ack_data}
    }
  end

  @doc """
  Acknowledges processed messages.
  """
  def ack(:ack_ref, successful, failed) do
    Enum.each(successful, fn message ->
      ack_message(message, :ack)
      EdgeRecordDeadLetter.forget(message)
    end)

    # Retry failed messages until their final JetStream delivery, then terminally
    # ack and emit a dead-letter signal so operators see poison messages before
    # the server discards them at max_deliver. A message its processor marked
    # terminal (TerminalMessageError) is handled so on the delivery that failed, and
    # one it marked transient (TransientMessageError) is retried with backoff. An
    # edge record is instead copied to its dead-letter stream at its threshold, and
    # acknowledged only once the copy is stored (EdgeRecordDeadLetter).
    Enum.each(failed, &ack_failed_message/1)

    :ok
  end

  @impl true
  def handle_message(_processor, %Message{} = message, _context) do
    subject = message.metadata[:subject]

    # Subjects are unprefixed in single-deployment deployments.
    base_subject = normalize_subject(subject)

    # Route message to appropriate batcher based on base subject
    batcher = determine_batcher(base_subject)

    # Add base_subject to metadata for batch processing
    updated_metadata = Map.put(message.metadata, :base_subject, base_subject)

    message
    |> Map.put(:metadata, updated_metadata)
    |> Message.put_batcher(batcher)
    |> flush_snapshot(base_subject)
  end

  # A page is already a bounded batch. The next page on its lane cannot
  # arrive until this receipt advances, so waiting for bulk flush stalls it.
  defp flush_snapshot(message, "exposure.snapshots." <> _) do
    message
    |> Message.put_batch_key(:snapshot)
    |> Message.put_batch_mode(:flush)
  end

  defp flush_snapshot(message, _subject), do: message

  defp normalize_subject(subject) when is_binary(subject), do: subject
  defp normalize_subject(_), do: ""

  # DB connection's search_path determines the schema
  @impl true
  def handle_batch(batcher, messages, batch_info, _context) do
    subject = batch_subject(messages)

    with_batch_span(subject, messages, fn ->
      run_batch(batcher, messages, batch_info)
    end)
  end

  @doc false
  # Wraps non-telemetry batch processing in a consumer span carrying span
  # links to the upstream trace contexts found in message headers.
  #
  # Telemetry subjects (otel.>, logs.>, including otel.metrics.>) are
  # explicitly excluded: creating a span while persisting spans/logs/metrics
  # would emit telemetry about telemetry and self-amplify the signal stream.
  def with_batch_span(subject, messages, fun) when is_function(fun, 0) do
    if telemetry_subject?(subject) do
      fun.()
    else
      with_current_tracer_span(
        "event_writer.process_batch",
        %{
          kind: :consumer,
          links: batch_links(messages),
          attributes: batch_span_attributes(messages)
        },
        fun
      )
    end
  end

  # `messaging.destination.name` is the delivering stream's filter subject, never the delivered
  # subject: some subjects embed a series key or a device address, which would make the attribute
  # unbounded and carry device identity into every span. A batch whose stream is unknown names
  # no destination.
  defp batch_span_attributes(messages) do
    attributes = %{
      "messaging.system" => "nats",
      "messaging.operation.name" => "process",
      "messaging.batch.message_count" => length(messages)
    }

    case batch_destination_template(messages) do
      template when is_binary(template) ->
        Map.put(attributes, "messaging.destination.name", template)

      nil ->
        attributes
    end
  end

  defp batch_destination_template([%{metadata: %{destination_template: template}} | _rest])
       when is_binary(template),
       do: template

  defp batch_destination_template(_messages), do: nil

  defp with_current_tracer_span(name, start_opts, fun) do
    Otel.span_with_tracer(current_tracer(), name, start_opts, fun)
  end

  # Application tracers survive SDK restarts in persistent_term. Key the hot-path
  # cache by provider PID so a restarted provider is queried exactly once per worker.
  defp current_tracer do
    provider = Otel.provider_identity()

    case Process.get(@tracer_cache_key) do
      {^provider, tracer} ->
        tracer

      _stale_or_missing ->
        {resolved_provider, tracer} = Otel.tracer_snapshot(__MODULE__, provider)
        Process.put(@tracer_cache_key, {resolved_provider, tracer})
        tracer
    end
  end

  @doc false
  # True for subjects carrying telemetry payloads; the batch consumer span must
  # never be created for these.
  def telemetry_subject?(subject) when is_binary(subject) do
    String.starts_with?(subject, "otel.") or String.starts_with?(subject, "logs.") or
      String.starts_with?(subject, "metrics.") or String.starts_with?(subject, "rum.")
  end

  def telemetry_subject?(_subject), do: false

  @doc false
  def configured_batcher_names(%Config{} = config) do
    config
    |> build_batchers()
    |> Keyword.keys()
  end

  @doc false
  # The processor `handle_batch/4` runs for a batcher.
  def processor_for_batcher(batcher), do: get_processor(batcher)

  @doc false
  # Builds span links from the W3C trace-context headers of up to
  # @max_batch_links distinct messages (deduplicated by trace/span id).
  def batch_links(messages) when is_list(messages) do
    messages
    |> Enum.reduce_while([], fn message, acc ->
      if length(acc) >= @max_batch_links do
        {:halt, acc}
      else
        case Propagation.extract_link(message_headers(message)) do
          nil -> {:cont, acc}
          link -> {:cont, put_new_link(acc, link)}
        end
      end
    end)
    |> Enum.reverse()
  end

  def batch_links(_messages), do: []

  defp put_new_link(links, %{trace_id: trace_id, span_id: span_id} = link) do
    duplicate? =
      Enum.any?(links, fn %{trace_id: existing_trace, span_id: existing_span} ->
        existing_trace == trace_id and existing_span == span_id
      end)

    if duplicate?, do: links, else: [link | links]
  end

  defp put_new_link(links, _link), do: links

  defp message_headers(%{metadata: metadata}) when is_map(metadata),
    do: Map.get(metadata, :headers)

  defp message_headers(_message), do: nil

  defp batch_subject([message | _rest]) do
    metadata = Map.get(message, :metadata) || %{}
    metadata[:base_subject] || normalize_subject(metadata[:subject])
  end

  defp batch_subject(_messages), do: ""

  defp run_batch(batcher, messages, batch_info) do
    processor = get_processor(batcher)
    start_time = System.monotonic_time()

    result = messages |> processor.process_batch() |> mark_transient()

    duration = System.monotonic_time() - start_time
    duration_ms = System.convert_time_unit(duration, :native, :millisecond)

    case result do
      {:ok, count} ->
        EventWriterTelemetry.emit_batch(:ok, messages, count, duration, %{
          stream: batcher,
          processor: processor
        })

        :telemetry.execute(
          [:serviceradar, :event_writer, :batch_processed],
          %{count: count, duration: duration_ms, batch_size: length(messages)},
          %{stream: batcher, processor: processor, batch_key: batch_info.batch_key}
        )

        Logger.debug("Processed batch",
          batcher: batcher,
          count: count,
          duration_ms: duration_ms
        )

        messages

      {:incomplete, count, failures} ->
        failed_by_message = Map.new(failures, fn {message, reason} -> {message, reason} end)
        reasons = Enum.map(failures, &elem(&1, 1))
        # The batch is logged by its most severe failure, so a record that failed for an
        # unexplained reason is not hidden behind a transient one before it.
        reason = Enum.find(reasons, hd(reasons), &(batch_failure_level(&1) == :error))
        log_batch_failure(batcher, reason, map_size(failed_by_message))

        EventWriterTelemetry.emit_batch(:ok, messages, count, duration, %{
          stream: batcher,
          processor: processor
        })

        Enum.map(messages, fn message ->
          case Map.get(failed_by_message, message) do
            nil -> message
            reason -> Message.failed(message, reason)
          end
        end)

      {:error, reason} ->
        EventWriterTelemetry.emit_batch(:error, messages, length(messages), duration, %{
          stream: batcher,
          processor: processor
        })

        :telemetry.execute(
          [:serviceradar, :event_writer, :batch_failed],
          %{count: length(messages)},
          %{stream: batcher, processor: processor, reason: inspect(reason)}
        )

        if log_batch_failure(batcher, reason, length(messages)) == :error do
          # No-op when no batch span is active (telemetry subjects).
          Otel.set_error(reason)
        end

        Enum.map(messages, &Message.failed(&1, reason))
    end
  end

  # A warehouse load that failed because StarRocks was unreachable, restarting or saturated
  # (`StreamLoad.transient?/1`), or because the trace write gate paused loads for an online
  # migration cutover (`:trace_migration_paused`), is not its records' fault. It is marked
  # transient, so it is redelivered with backoff and logged as a rate-limited warning until
  # the final delivery dead-letters it. A load the warehouse rejected for its data or schema
  # stays an error.
  defp mark_transient({:error, reason}), do: {:error, transient_reason(reason)}

  defp mark_transient({:incomplete, count, failures}),
    do:
      {:incomplete, count,
       Enum.map(failures, fn {message, reason} -> {message, transient_reason(reason)} end)}

  defp mark_transient(result), do: result

  @doc false
  def transient_reason({:warehouse_load, _dataset, load_reason} = reason) do
    if StreamLoad.transient?(load_reason),
      do: %TransientMessageError{reason: reason},
      else: reason
  end

  def transient_reason(:trace_migration_paused = reason),
    do: %TransientMessageError{reason: reason}

  def transient_reason(reason)
      when reason in [:exposure_delivery_busy, :exposure_delivery_ownership_lost],
      do: %TransientMessageError{reason: reason}

  def transient_reason({:exposure_delivery_session_unavailable, _} = reason),
    do: %TransientMessageError{reason: reason}

  def transient_reason(reason), do: reason

  # Returns the level it logged at. A denied republish is logged once per subject by the broker
  # error filter, and a refused edge record once by its dead-letter; both are dead-lettered
  # (`EdgeRecordDeadLetter.terminal?/1`), so they are not logged again for every batch.
  # Alert-evaluation backpressure never reaches here: processors defer it to
  # `ServiceRadar.EventWriter.AlertAdmissionBacklog` and succeed.
  #
  # A transient failure (a Dgraph leader election, a timeout) is redelivered with backoff and
  # dead-lettered, as an error, only at the stream's threshold. Until then it is a warning, at
  # most one per batcher per minute, counting the batches held back.
  defp log_batch_failure(batcher, reason, message_count) do
    {level, text, metadata} =
      case batch_failure_level(reason) do
        :transient ->
          case LogRateLimit.admit(
                 {:transient_batch_failure, batcher},
                 @transient_log_interval_ms
               ) do
            {:log, suppressed} ->
              {:warning, "Batch holds records that failed transiently; redelivering them",
               [suppressed_batches: suppressed]}

            :suppress ->
              {:debug, "Batch holds records that failed transiently; redelivering them", []}
          end

        :error ->
          {:error, "Batch processing failed", []}

        :debug ->
          {:debug, quiet_batch_failure_text(reason), []}
      end

    Logger.log(
      level,
      text,
      [batcher: batcher, reason: inspect(reason), message_count: message_count] ++ metadata
    )

    level
  end

  defp batch_failure_level(%TransientMessageError{reason: :exposure_delivery_busy}), do: :debug

  defp batch_failure_level(%struct{})
       when struct in [EdgeRecordTransientError, TransientMessageError], do: :transient

  defp batch_failure_level(%struct{})
       when struct in [PublishDeniedError, EdgeRecordRefusedError, EdgeRecordDeferredError],
       do: :debug

  defp batch_failure_level(_reason), do: :error

  defp quiet_batch_failure_text(%PublishDeniedError{}),
    do: "Batch holds records whose republish the NATS broker denied"

  # Private functions

  defp quiet_batch_failure_text(%EdgeRecordRefusedError{}),
    do: "Batch holds edge records the processor refused"

  defp quiet_batch_failure_text(%EdgeRecordDeferredError{}),
    do: "Recovery receipt committed; awaiting remaining work"

  defp quiet_batch_failure_text(%TransientMessageError{reason: :exposure_delivery_busy}),
    do: "Exposure delivery bucket busy on peer replica; redelivering colliding records"

  @impl true
  def handle_failed(messages, _context) do
    Enum.each(messages, fn message ->
      {level, text} =
        cond do
          deferred?(message) ->
            {:debug, "Recovery receipt committed; awaiting remaining work"}

          recovery_message?(message) ->
            {:warning, "Recovery delivery failed; retaining it for redelivery"}

          EdgeRecordDeadLetter.terminal?(message) ->
            {:debug, "Message cannot succeed on redelivery; dead-lettering it"}

          # Its batch logged it (`log_batch_failure/3`), rate-limited.
          match?(%{status: {:failed, %EdgeRecordTransientError{}}}, message) ->
            {:debug, "Edge record failed transiently; redelivering it"}

          transient_failure?(message) ->
            {:debug, "Message failed transiently; redelivering it"}

          # Its dead letter is logged as an error (`emit_dead_letter/1`).
          terminal_failure?(message) ->
            {:debug, "Message can never be stored; terminating it"}

          true ->
            {:warning, "Message failed"}
        end

      Logger.log(level, text,
        subject: message.metadata[:subject],
        reason: inspect(message.status)
      )
    end)

    messages
  end

  defp ack_failed_message(message) do
    cond do
      deferred?(message) or recovery_message?(message) ->
        ack_message(message, {:nack, backoff_ms(message)})

      EdgeRecordDeadLetter.applies?(message) ->
        ack_failed_edge_record(message)

      terminal_failure?(message) or JetStreamAck.final_delivery?(message) ->
        emit_dead_letter(message)
        ack_message(message, :term)

      edge_record_message?(message) or transient_failure?(message) ->
        ack_message(message, {:nack, backoff_ms(message)})

      true ->
        ack_message(message, :nack)
    end
  end

  defp deferred?(%{status: {:failed, %EdgeRecordDeferredError{}}}), do: true
  defp deferred?(_), do: false

  defp terminal_failure?(%{status: {:failed, %TerminalMessageError{}}}), do: true
  defp terminal_failure?(_message), do: false

  defp transient_failure?(%{status: {:failed, %TransientMessageError{}}}), do: true
  defp transient_failure?(_message), do: false

  defp recovery_message?(%{metadata: %{subject: "telemetry.edge-record-recovery.v1"}}), do: true
  defp recovery_message?(_), do: false

  # Never +TERM an edge record: the gateway already released the agent's copy. At its threshold
  # the record is copied to the dead-letter stream, and only a stored copy lets the source go.
  defp ack_failed_edge_record(message) do
    cond do
      not EdgeRecordDeadLetter.due?(message) ->
        EdgeRecordDeadLetter.note_failure(message)
        ack_message(message, {:nack, backoff_ms(message)})

      EdgeRecordDeadLetter.dead_letter(message) == :ok ->
        ack_message(message, :ack)

      true ->
        ack_message(message, {:nack, backoff_ms(message)})
    end
  end

  defp backoff_ms(message) do
    delivery_count = get_in(message.metadata, [:jetstream_ack, :delivery_count]) || 1
    10_000 * Bitwise.bsl(1, min(max(delivery_count, 1), 4) - 1)
  end

  defp edge_record_message?(%{metadata: %{subject: "telemetry.edge-record" <> _}}), do: true
  defp edge_record_message?(_message), do: false

  defp emit_dead_letter(%{metadata: metadata, status: status}) do
    ack = metadata[:jetstream_ack] || %{}

    EventWriterTelemetry.emit_dead_letter(%{
      subject: metadata[:subject],
      stream: ack[:stream],
      consumer: ack[:consumer],
      delivery_count: ack[:delivery_count],
      max_deliver: metadata[:max_deliver],
      reason_class: EventWriterTelemetry.failure_class(status)
    })

    Logger.error("EventWriter message reached terminal JetStream delivery",
      subject: metadata[:subject],
      stream: ack[:stream],
      consumer: ack[:consumer],
      delivery_count: ack[:delivery_count],
      max_deliver: metadata[:max_deliver],
      reason: inspect(status)
    )
  end

  defp build_batchers(config) do
    # Collapse all raw-flow streams (live + drain + extras) onto :flows_raw so
    # the batcher set matches batcher_rules/0 routing (flows.raw.* → :flows_raw).
    stream_batchers =
      Enum.reduce(config.streams, [], fn stream, acc ->
        batcher_name =
          if Config.flow_stream?(stream) do
            :flows_raw
          else
            stream_to_batcher_name(stream.name)
          end

        if Keyword.has_key?(acc, batcher_name) do
          acc
        else
          Keyword.put(acc, batcher_name,
            batch_size: stream[:batch_size] || config.batch_size,
            batch_timeout: stream[:batch_timeout] || config.batch_timeout
          )
        end
      end)

    # handle_message routes by subject via batcher_rules/0. Stream names do
    # not always match those atoms (EVENTS covers events.flow.attribution,
    # which is :flow_attribution). Idle extra batchers are cheap; a missing
    # one crashes every matching message.
    batcher_opts = [batch_size: config.batch_size, batch_timeout: config.batch_timeout]

    stream_batchers =
      Enum.reduce(batcher_rules(), stream_batchers, fn {batcher, _matcher}, acc ->
        if Keyword.has_key?(acc, batcher) do
          acc
        else
          Keyword.put(acc, batcher, batcher_opts)
        end
      end)

    stream_batchers =
      if Keyword.has_key?(stream_batchers, :default) do
        stream_batchers
      else
        Keyword.put(stream_batchers, :default, batcher_opts)
      end

    size_warehouse_batchers(stream_batchers, config, warehouse_sizing(config))
  end

  # Batchers whose processor loads the StarRocks warehouse. Each of their
  # batches becomes one Stream Load call (split by rows/bytes in
  # `Destination`), so their batch shape is the warehouse load shape.
  @warehouse_batchers [
    :exposure_transitions,
    :exposure_dimensions,
    :exposure_snapshots,
    :flows_raw,
    :flow_attribution_observations,
    :flow_attribution,
    :metrics,
    :otel_metrics,
    :otel_traces,
    :telemetry,
    :logs,
    :events,
    :axis_mqtt_events,
    :falco,
    :trivy,
    :mtr_results,
    :availability_transitions,
    :rum_beacons,
    :bmp_causal,
    :arancini_causal,
    :arancini_peers,
    :siem_causal,
    :analytics_predictions,
    :analytics_inventory
  ]

  # Events are watched as they happen (alarms, live event tables), so their
  # batches flush after at most this long. They pay for it in loads: at most one
  # per worker per flush, against one per `max_age_ms` for the other batchers.
  @live_event_batchers [:events, :axis_mqtt_events]
  @live_event_max_age_ms 3_000

  @doc false
  def warehouse_batchers, do: @warehouse_batchers

  defp warehouse_sizing(%Config{} = config) do
    if Destination.enabled?() do
      Map.merge(
        %{max_ack_pending: config.max_ack_pending},
        Map.new(Destination.stream_load_limits())
      )
    end
  end

  @doc false
  # With the warehouse enabled, a bulk batch flushes after the Stream
  # Load max age rather than the CNPG-sized batch timeout, and holds up to half
  # of its consumer's `max_ack_pending` messages, whether that raises or caps
  # the configured size: the producer cannot deliver more than
  # `max_ack_pending` unacked messages, so a larger batch would only ever flush
  # on age, and half leaves room for the next batch to fill while this one
  # loads. Batchers sharing one consumer (`:events` and `:flow_attribution`
  # both read EVENTS) split that headroom, so in the worst case they flush on
  # age instead of stalling. A busy stream then flushes on size and a quiet one
  # on age. Live event batchers flush sooner. Without the warehouse, or when
  # `max_ack_pending` is unknown, the batch size is left as configured.
  def size_warehouse_batchers(batchers, _config, nil), do: batchers

  def size_warehouse_batchers(batchers, %Config{} = config, sizing) do
    Enum.map(batchers, fn {name, opts} ->
      if name in @warehouse_batchers do
        max_ack_pending = batcher_max_ack_pending(config, name) || sizing.max_ack_pending
        timeout = warehouse_batch_timeout(name, sizing.max_age_ms)
        size = batch_size_for(Keyword.fetch!(opts, :batch_size), max_ack_pending)
        rest = Keyword.drop(opts, [:batch_size, :batch_timeout])
        {name, [batch_size: size, batch_timeout: timeout] ++ rest}
      else
        {name, opts}
      end
    end)
  end

  defp warehouse_batch_timeout(name, max_age_ms) when name in @live_event_batchers,
    do: min(max_age_ms, @live_event_max_age_ms)

  defp warehouse_batch_timeout(_name, max_age_ms), do: max_age_ms

  defp batch_size_for(configured, nil), do: configured
  defp batch_size_for(_configured, max_ack_pending), do: max(div(max_ack_pending, 2), 1)

  defp batcher_max_ack_pending(%Config{streams: streams}, name) when is_list(streams) do
    Enum.find_value(streams, fn stream ->
      batcher =
        if Config.flow_stream?(stream), do: :flows_raw, else: stream_to_batcher_name(stream.name)

      if batcher == name, do: stream[:consumer_max_ack_pending]
    end)
  end

  defp batcher_max_ack_pending(_config, _name), do: nil

  defp determine_batcher(subject) when is_binary(subject) do
    Enum.find_value(batcher_rules(), :default, fn {batcher, matcher} ->
      if matcher.(subject), do: batcher
    end)
  end

  defp ack_message(%{acknowledger: {_, _, ack_data}} = message, action) do
    telemetry_action =
      case action do
        {:nack, _delay_ms} -> :nack
        action -> action
      end

    case ack_data[:ack_fun] do
      ack_fun when is_function(ack_fun, 1) ->
        ack_started = System.monotonic_time()

        case safe_invoke_ack(ack_fun, action) do
          :ok ->
            EventWriterTelemetry.emit_ack(
              telemetry_action,
              :ok,
              ack_latency(message, ack_started),
              message.metadata[:subject]
            )

            :ok

          {:error, reason} ->
            EventWriterTelemetry.emit_ack(
              telemetry_action,
              :error,
              ack_latency(message, ack_started),
              message.metadata[:subject]
            )

            Logger.debug("Failed to publish EventWriter ack",
              action: action,
              reason: inspect(reason),
              subject: message.metadata[:subject],
              reply_to: message.metadata[:reply_to]
            )
        end

      _ ->
        :ok
    end
  end

  defp ack_message(_message, _action), do: :ok

  defp ack_latency(%{metadata: %{received_monotonic: received_at}}, _ack_started)
       when is_integer(received_at) do
    max(System.monotonic_time() - received_at, 0)
  end

  defp ack_latency(_message, ack_started), do: max(System.monotonic_time() - ack_started, 0)

  defp safe_invoke_ack(ack_fun, action) when is_function(ack_fun, 1) do
    case ack_fun.(action) do
      {:error, _reason} = error -> error
      _ -> :ok
    end
  rescue
    error ->
      {:error, error}
  catch
    :exit, reason ->
      {:error, {:exit, reason}}

    kind, reason ->
      {:error, {kind, reason}}
  end

  defp batcher_rules do
    [
      {:logs, &log_subject?/1},
      {:default, &ignore_events_subject?/1},
      {:analytics_predictions, &analytics_predictions_subject?/1},
      {:analytics_inventory, &String.starts_with?(&1, "signals.analytics.inventory.")},
      {:bmp_causal, &bmp_or_analytics_subject?/1},
      {:arancini_causal, &arancini_causal_subject?/1},
      {:arancini_peers, &arancini_peers_subject?/1},
      {:arancini_routers, &arancini_routers_subject?/1},
      {:siem_causal, &siem_causal_subject?/1},
      {:pdns_ocsf, &pdns_ocsf_subject?/1},
      {:falco, &falco_subject?/1},
      {:trivy, &trivy_subject?/1},
      {:exposure_dimensions, &String.starts_with?(&1, "exposure.dimensions.")},
      {:exposure_snapshots, &String.starts_with?(&1, "exposure.")},
      {:exposure_transitions, &String.starts_with?(&1, "vulnerability.assessment.transitions.")},
      {:k8s_nodes, &k8s_nodes_subject?/1},
      {:k8s_inventory, &k8s_inventory_subject?/1},
      {:scan_results, &scan_results_subject?/1},
      {:mtr_results, &mtr_results_subject?/1},
      {:availability_transitions, &String.starts_with?(&1, "availability.transitions.")},
      {:rum_beacons, &String.starts_with?(&1, "rum.beacons.")},
      {:otel_metrics, &String.starts_with?(&1, "otel.metrics")},
      {:otel_traces, &String.starts_with?(&1, "otel.traces")},
      {:metrics, &String.starts_with?(&1, "metrics.")},
      {:logs, &String.starts_with?(&1, "logs.")},
      {:flow_attribution, &String.starts_with?(&1, "events.flow.attribution")},
      {:events, &String.starts_with?(&1, "events.")},
      {:axis_mqtt_events, &mqtt_events_subject?/1},
      # MUST precede the generic :telemetry rule below -- both match a
      # "telemetry." prefix, and find_value/2 takes the first match.
      {:edge_record_recovery, &(&1 == "telemetry.edge-record-recovery.v1")},
      {:edge_record, &String.starts_with?(&1, "telemetry.edge-record.")},
      {:edge_record_audit, &String.starts_with?(&1, "telemetry.edge-record-audit.")},
      {:edge_record_security_quarantine,
       &String.starts_with?(&1, "telemetry.edge-record-security-quarantine.")},
      {:edge_record_dead_letter, &String.starts_with?(&1, "telemetry.edge-record-dlq.")},
      {:telemetry, &String.starts_with?(&1, "telemetry.")},
      # Catch-all before specific prefixes are unnecessary: every raw-flow
      # subject (netflow/sflow/ipfix/extensions) must hit Processors.Flows.
      # flow.host-slice.* is intentionally excluded (attribution joining is
      # currently unsupported / out of scope for this pipeline).
      {:flows_raw, &String.starts_with?(&1, "flows.raw.")},
      {:flow_attribution_observations, &String.starts_with?(&1, "flows.attribution.observations")}
    ]
  end

  defp log_subject?(subject) do
    String.starts_with?(subject, "logs.otel") or
      subject == "logs.syslog" or
      String.starts_with?(subject, "logs.syslog.processed") or
      subject == "logs.snmp" or
      String.starts_with?(subject, "logs.snmp.processed") or
      String.starts_with?(subject, "logs.internal.processed")
  end

  defp ignore_events_subject?(subject) do
    String.starts_with?(subject, "events.syslog") or
      String.starts_with?(subject, "events.snmp") or
      String.starts_with?(subject, "snmp.traps")
  end

  defp analytics_predictions_subject?(subject),
    do:
      subject == "signals.analytics.predictions" or
        String.starts_with?(subject, "signals.analytics.predictions.")

  # BMP routing events AND the generic analytics-signal catch-all (`signals.analytics.*`,
  # e.g. overlay verdicts) share the AnalyticsSignals processor + batcher.
  defp bmp_or_analytics_subject?(subject),
    do:
      subject == "bmp.events" or String.starts_with?(subject, "bmp.events.") or
        subject == "signals.analytics" or
        String.starts_with?(subject, "signals.analytics.")

  defp arancini_causal_subject?(subject),
    do: subject == "arancini.updates" or String.starts_with?(subject, "arancini.updates.")

  defp arancini_peers_subject?(subject),
    do: subject == "arancini.peers" or String.starts_with?(subject, "arancini.peers.")

  defp arancini_routers_subject?(subject),
    do: subject == "arancini.routers" or String.starts_with?(subject, "arancini.routers.")

  defp siem_causal_subject?(subject),
    do: subject == "siem.events" or String.starts_with?(subject, "siem.events.")

  defp pdns_ocsf_subject?(subject),
    do: subject == "pdns.ocsf" or String.starts_with?(subject, "pdns.ocsf.")

  defp falco_subject?(subject), do: subject == "falco" or String.starts_with?(subject, "falco.")

  defp trivy_subject?(subject),
    do: subject == "trivy.report" or String.starts_with?(subject, "trivy.report.")

  defp k8s_nodes_subject?(subject), do: subject == "inventory.k8s.nodes"

  defp k8s_inventory_subject?(subject),
    do:
      subject == "inventory.k8s.public_endpoints" or
        String.starts_with?(subject, "inventory.k8s.public_endpoints.")

  # Ad-hoc scan and MTR results have dedicated streams and processors. Without a
  # rule here they fall through to `:default`, whose processor acks and drops
  # them, so the traces never reach storage.
  defp scan_results_subject?(subject),
    do: subject == "scans.results" or String.starts_with?(subject, "scans.results.")

  defp mtr_results_subject?(subject),
    do: subject == "mtr.results" or String.starts_with?(subject, "mtr.results.")

  defp mqtt_events_subject?(subject),
    do: subject == "mqtt.events" or String.starts_with?(subject, "mqtt.events.")

  defp get_processor(:otel_metrics), do: ServiceRadar.EventWriter.Processors.OtelMetrics

  defp get_processor(:availability_transitions),
    do: ServiceRadar.EventWriter.Processors.AvailabilityTransitions

  defp get_processor(:otel_traces), do: ServiceRadar.EventWriter.Processors.OtelTraces

  defp get_processor(:flow_attribution),
    do: ServiceRadar.EventWriter.Processors.FlowAttributionUpdates

  defp get_processor(:exposure_dimensions),
    do: ServiceRadar.EventWriter.Processors.ExposureDimensions

  defp get_processor(:exposure_snapshots),
    do: ServiceRadar.EventWriter.Processors.ExposureSnapshots

  defp get_processor(:exposure_transitions),
    do: ServiceRadar.EventWriter.Processors.ExposureTransitions

  defp get_processor(:events), do: Events
  defp get_processor(:axis_mqtt_events), do: AxisMqttEvents
  defp get_processor(:pdns_ocsf), do: PowerDNS
  defp get_processor(:falco), do: ServiceRadar.EventWriter.Processors.FalcoEvents
  defp get_processor(:trivy), do: ServiceRadar.EventWriter.Processors.TrivyReports
  defp get_processor(:k8s_inventory), do: ServiceRadar.EventWriter.Processors.K8sPublicEndpoints
  defp get_processor(:k8s_nodes), do: ServiceRadar.EventWriter.Processors.K8sNodes
  defp get_processor(:scan_results), do: ServiceRadar.EventWriter.Processors.AdhocScan
  defp get_processor(:mtr_results), do: ServiceRadar.EventWriter.Processors.Mtr

  defp get_processor(:rum_beacons), do: ServiceRadar.EventWriter.Processors.RumBeacons
  defp get_processor(:bmp_causal), do: AnalyticsSignals
  defp get_processor(:arancini_causal), do: AnalyticsSignals
  defp get_processor(:arancini_peers), do: AnalyticsSignals
  defp get_processor(:arancini_routers), do: BmpRouterState
  defp get_processor(:siem_causal), do: AnalyticsSignals
  defp get_processor(:analytics_predictions), do: AnalyticsSignals
  defp get_processor(:analytics_inventory), do: AnalyticsSignals
  defp get_processor(:causal_signals), do: AnalyticsSignals
  defp get_processor(:logs), do: ServiceRadar.EventWriter.Processors.Logs
  defp get_processor(:metrics), do: Metrics
  defp get_processor(:telemetry), do: Telemetry
  defp get_processor(:edge_record_recovery), do: EdgeRecord
  defp get_processor(:edge_record), do: EdgeRecord
  defp get_processor(:edge_record_audit), do: EdgeRecord

  defp get_processor(:edge_record_security_quarantine),
    do: ServiceRadar.EventWriter.Processors.EdgeRecordQuarantine

  defp get_processor(:edge_record_dead_letter),
    do: ServiceRadar.EventWriter.Processors.EdgeRecordDeadLetter

  defp get_processor(:flows_raw), do: Flows

  defp get_processor(:flow_attribution_observations),
    do: ServiceRadar.EventWriter.Processors.FlowAttributionObservations

  defp get_processor(:sflow_raw), do: Flows
  defp get_processor(:netflow_raw), do: Flows
  defp get_processor(_), do: Default

  # Map a configured stream name to its batcher atom WITHOUT minting atoms from runtime
  # config. Every real batcher (`:events`, `:metrics`, `:bmp_causal`,
  # `:analytics_predictions`, ...) already exists as a compile-time literal in
  # `batcher_rules/0` + `get_processor/1`, so `String.to_existing_atom/1` resolves them;
  # an unknown/custom stream name has no routing rule pointing at it, so it falls back to
  # the `:default` batcher (its messages route to the Default processor).
  defp stream_to_batcher_name(stream_name) do
    stream_name
    |> String.downcase()
    |> String.replace(~r/[^a-z0-9]/, "_")
    |> String.to_existing_atom()
  rescue
    ArgumentError -> :default
  end
end
