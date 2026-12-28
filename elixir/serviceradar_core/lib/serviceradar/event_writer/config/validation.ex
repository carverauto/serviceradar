defmodule ServiceRadar.EventWriter.Config.Validation do
  @moduledoc false

  alias ServiceRadar.EventWriter.Config.Flows
  alias ServiceRadar.EventWriter.Config.Sizing
  alias ServiceRadar.EventWriter.Config.Streams

  # Durables earlier releases created that nothing consumes any more. The shared
  # pipeline deletes them once its own consumers are ready, so they do not sit
  # on the server as dead state with an ever-growing pending count.
  @retired_consumers [
    # Core's standalone log promotion consumer. The LOGS consumer already
    # promotes every log on the same stream, so the two promoted each processed
    # log twice, under different event ids.
    %{stream_name: "events", consumer_name: "log-promotion"},
    # The retired Go db-event-writer service, which this EventWriter replaced.
    %{stream_name: "events", consumer_name: "db-event-writer"},
    # The retired zen rules engine; the LOGS consumer reads its logs.* subjects.
    %{stream_name: "events", consumer_name: "zen-consumer"},
    # EventWriter's former FLOW_ATTRIBUTION stream config; EVENTS now reads
    # events.flow.attribution and routes it to the :flow_attribution batcher.
    %{stream_name: "events", consumer_name: "serviceradar-event-writer-flow-attribution"},
    %{stream_name: "events", consumer_name: "serviceradar-event-writer-bmp-causal"}
  ]

  def retired_consumers_for(consumer_name) when is_binary(consumer_name) do
    events_retired =
      Enum.map(["SFLOW_RAW", "NETFLOW_RAW", "BMP_CAUSAL"], fn source_name ->
        %{stream_name: "events", consumer_name: Sizing.durable_name(consumer_name, source_name)}
      end)

    attributed_durable = Sizing.durable_name(consumer_name, "ATTRIBUTED_FLOW")

    attributed_retired = [
      %{stream_name: "events", consumer_name: attributed_durable},
      %{stream_name: "attributed_flow", consumer_name: attributed_durable}
    ]

    Enum.uniq(@retired_consumers ++ events_retired ++ attributed_retired)
  end

  # WorkQueue permits only one durable whose filter covers a subject. Every worker
  # binds this same durable; a second configured recovery consumer is a startup error.
  # Four MiB covers both bounded five-record attempts, including transport overhead.
  def assert_recovery_stream!(streams) do
    recovery =
      Enum.filter(streams, fn stream ->
        stream.name == "EDGE_RECORD_RECOVERY" or
          Sizing.jetstream_stream_name(stream) == "TELEMETRY_EDGE_RECORD_RECOVERY_V1"
      end)

    case recovery do
      [] ->
        :ok

      [stream] ->
        if !recovery_stream_safe?(stream),
          do:
            raise(
              ArgumentError,
              "unsafe EDGE_RECORD_RECOVERY stream: require WorkQueue, no age expiry, and at least 4 MiB"
            )

      _ ->
        raise ArgumentError, "EDGE_RECORD_RECOVERY requires one shared durable consumer"
    end
  end

  defp recovery_stream_safe?(stream) do
    fixed = [
      :name,
      :stream_name,
      :subject,
      :processor,
      :allow_stream_fallback,
      :batch_size,
      :stream_retention,
      :stream_storage,
      :stream_discard,
      :consumer_max_deliver
    ]

    Map.take(stream, fixed) == Map.take(Streams.edge_record_recovery_stream(), fixed) and
      is_integer(stream[:stream_max_bytes]) and stream.stream_max_bytes >= 4_194_304 and
      stream[:stream_max_age] === 0 and
      is_nil(stream[:dead_letter_after_deliveries]) and
      stream[:ensure_stream] != false and stream[:reconcile_stream_shape] != false and
      stream[:consumer_deliver_policy] in [nil, :all]
  end

  # The bulk and audit streams follow the recovery model: WorkQueue permits only
  # one durable whose filter covers a subject, so every worker binds the same
  # owning durable and a second configured source consumer is a startup error.
  # No age expiry (a stuck record alerts, it never expires), and the same 4 MiB
  # floor. Unlike recovery, the dead-letter threshold is required: without it a
  # poison record would retry forever instead of dead-lettering after 20.
  def assert_edge_record_stream!(streams) do
    for name <- ["EDGE_RECORD", "EDGE_RECORD_AUDIT"] do
      prod =
        if name == "EDGE_RECORD",
          do: Streams.edge_record_stream(),
          else: Streams.edge_record_audit_stream()

      matching =
        Enum.filter(streams, fn stream ->
          stream.name == name or
            Sizing.jetstream_stream_name(stream) == Sizing.jetstream_stream_name(prod)
        end)

      case matching do
        [] ->
          :ok

        [stream] ->
          if !edge_record_stream_safe?(stream, prod),
            do:
              raise(
                ArgumentError,
                "unsafe #{name} stream: require WorkQueue, no age expiry, ordered drain, " <>
                  "a dead-letter threshold of 20, and at least 4 MiB"
              )

        _ ->
          raise ArgumentError, "#{name} requires one shared durable consumer"
      end
    end

    :ok
  end

  defp edge_record_stream_safe?(stream, prod) do
    fixed = [
      :name,
      :stream_name,
      :subject,
      :processor,
      :allow_stream_fallback,
      :batch_size,
      :stream_retention,
      :stream_storage,
      :stream_discard,
      :consumer_max_deliver
    ]

    Map.take(stream, fixed) == Map.take(prod, fixed) and
      is_integer(stream[:stream_max_bytes]) and stream.stream_max_bytes >= 4_194_304 and
      stream[:stream_max_age] === 0 and
      stream[:dead_letter_after_deliveries] == 20 and
      stream[:ensure_stream] != false and stream[:reconcile_stream_shape] != false and
      stream[:consumer_deliver_policy] in [nil, :all]
  end

  @doc false
  def assert_no_canonical_consumer_collisions!(streams, consumer_base)
      when is_list(streams) and is_binary(consumer_base) do
    # Durables are per JetStream stream: entries on different streams may
    # intentionally share durable_source_name so a pre-existing ACK cursor resumes.
    streams
    |> Enum.group_by(&Sizing.jetstream_stream_name/1)
    |> Enum.each(fn {js_stream, group} ->
      durables =
        Enum.map(group, fn stream ->
          key = Map.get(stream, :durable_source_name) || stream.name
          Sizing.durable_name(consumer_base, key)
        end)

      # Private functions

      if length(durables) != length(Enum.uniq(durables)) do
        raise ArgumentError,
              "colliding JetStream durable names on stream #{inspect(js_stream)} after canonicalization: #{inspect(durables)}"
      end
    end)

    # Pull inboxes are connection-global (one Gnat per producer).
    pull_keys =
      Enum.map(streams, fn stream ->
        suffix =
          stream.name
          |> String.downcase()
          |> String.replace(~r/[^a-z0-9]+/, "_")
          |> String.trim("_")

        "#{consumer_base}.#{suffix}"
      end)

    if length(pull_keys) != length(Enum.uniq(pull_keys)) do
      raise ArgumentError,
            "colliding pull inbox keys after canonicalization: #{inspect(pull_keys)}"
    end

    :ok
  end

  @doc false
  def assert_valid_event_writer_stream_subject!(stream) when is_map(stream) do
    subject = Map.get(stream, :subject) || Map.get(stream, "subject")

    cond do
      not is_binary(subject) or subject == "" ->
        :ok

      # Concrete flows.raw leaves are the only allowed EventWriter flow filters.
      Flows.exact_raw_flow_subject?(subject) ->
        :ok

      String.starts_with?(subject, "flow.host-slice.") ->
        raise ArgumentError,
              "EventWriter stream config rejects flow.host-slice.* subjects " <>
                "(host-slice attribution joining is currently unsupported/out of scope): #{inspect(subject)}"

      # Reject any NATS filter that intersects flows.raw.> or flow.host-slice.>
      # (symbolic intersection, not finite probe leaves).
      Flows.nats_filter_overlaps_flow_namespace?(subject) ->
        raise ArgumentError,
              "EventWriter stream config rejects filter #{inspect(subject)} that intersects " <>
                "flows.raw.> / flow.host-slice.> (would double-consume with NETFLOW/SFLOW leaves)"

      true ->
        :ok
    end
  end

  @doc false
  def assert_valid_flow_pipeline_subject!(stream) when is_map(stream) do
    assert_valid_event_writer_stream_subject!(stream)
    subject = Map.get(stream, :subject) || Map.get(stream, "subject")

    if is_binary(subject) and subject != "" and not Flows.exact_raw_flow_subject?(subject) do
      raise ArgumentError,
            "flow EventWriter pipeline only accepts concrete flows.raw.* subjects, got: #{inspect(subject)}"
    end

    :ok
  end
end
