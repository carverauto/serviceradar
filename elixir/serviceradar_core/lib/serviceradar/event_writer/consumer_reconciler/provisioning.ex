defmodule ServiceRadar.EventWriter.ConsumerReconciler.Provisioning do
  @moduledoc false
  alias Gnat.Jetstream.API.Util
  alias ServiceRadar.EventWriter.Config
  alias ServiceRadar.EventWriter.ConsumerSetup
  alias ServiceRadar.EventWriter.EdgeRecordStreamCutover
  alias ServiceRadar.NATS.JetstreamConsumer
  alias ServiceRadar.TelemetryWriter.StateStreamSpec

  require Logger

  @edge_cutover_poll_ms 1_000

  # The edge-retention tick: edge source streams are not multi-owner watches, so
  # without this their shape would converge only at (re)connect. Absent streams
  # are created, converted streams are diff-reconciled, and limits streams cut
  # over to WorkQueue behind the drain barrier. The cutover is single-flighted
  # cluster-wide by stream name: when another core holds it, this tick skips
  # and retries next pass. One core likewise drains one stream at a time: while
  # it holds a stream's cutover lock, later streams wait for the next tick (see
  # `start_edge_cutover/3`), because one process cannot hold two global names.
  def reconcile_edge_retention(%{connected: true, conn: conn, config: config} = state)
      when is_pid(conn) do
    request = request_fun(conn)

    config
    |> edge_source_streams()
    |> Enum.reject(&Map.has_key?(state.edge_cutovers, Config.jetstream_stream_name(&1)))
    |> Enum.reduce(state, fn stream, state -> converge_edge_stream(state, request, stream) end)
  end

  def reconcile_edge_retention(state), do: state

  def edge_source_streams(config) do
    Enum.filter(config.streams, fn stream ->
      Map.get(stream, :name) in ["EDGE_RECORD", "EDGE_RECORD_AUDIT"] and
        Map.get(stream, :ensure_stream, true) != false
    end)
  end

  defp converge_edge_stream(%{conn: conn, config: config} = state, request, stream) do
    stream_name = Config.jetstream_stream_name(stream)

    case JetstreamConsumer.stream_info(request, stream_name, nil) do
      :absent ->
        ensure_edge_stream(conn, config, stream)
        state

      {:ok, %{"retention" => "limits"}, _stored} ->
        start_edge_cutover(state, request, stream)

      {:ok, _current, _stored} ->
        ensure_edge_stream(conn, config, stream)
        state

      {:error, reason} ->
        Logger.warning("Edge-record stream shape check failed; retrying next tick",
          stream: stream_name,
          reason: inspect(reason)
        )

        state
    end
  end

  # The cluster-wide lock is held for the whole drain and released when the
  # cutover finishes or is abandoned; when another core holds it, this tick
  # skips and retries next pass.
  #
  # One process holds at most one lock name: OTP logs "registered under
  # several names" and refuses the second registration, which the `:no`
  # branch below would misread as another core holding the lock. While this
  # core is draining a stream, later streams wait for the next tick instead
  # of registering a second name on this process. The per-stream lock names
  # are unchanged, so a core on the previous release still mutually excludes
  # the same stream during a rolling upgrade.
  defp start_edge_cutover(%{edge_cutovers: cutovers} = state, _request, _stream)
       when cutovers != %{} do
    state
  end

  defp start_edge_cutover(%{conn: conn, config: config} = state, request, stream) do
    stream_name = Config.jetstream_stream_name(stream)

    case :global.register_name(edge_cutover_lock(stream_name), self()) do
      :yes ->
        case EdgeRecordStreamCutover.start(request, config, stream) do
          {:draining, cutover} ->
            schedule_edge_cutover_poll(conn, stream_name)
            entry = %{stream: stream, cutover: cutover}
            %{state | edge_cutovers: Map.put(state.edge_cutovers, stream_name, entry)}

          result ->
            :global.unregister_name(edge_cutover_lock(stream_name))
            finish_edge_cutover(result, request, conn, config, stream)
            state
        end

      :no ->
        Logger.info(
          "Edge-record stream cutover already running on another core; retrying next tick",
          stream: stream_name
        )

        state
    end
  end

  def poll_edge_cutover(%{conn: conn, config: config} = state, stream_name, entry) do
    request = request_fun(conn)

    case EdgeRecordStreamCutover.poll(request, entry.cutover) do
      {:draining, cutover} ->
        schedule_edge_cutover_poll(conn, stream_name)
        entry = %{entry | cutover: cutover}
        %{state | edge_cutovers: Map.put(state.edge_cutovers, stream_name, entry)}

      result ->
        :global.unregister_name(edge_cutover_lock(stream_name))
        finish_edge_cutover(result, request, conn, config, entry.stream)
        %{state | edge_cutovers: Map.delete(state.edge_cutovers, stream_name)}
    end
  end

  # A cutover whose connection dropped mid-drain is unsealed on the new
  # connection before anything else; the next tick starts it again.
  def abort_edge_cutovers(%{edge_cutovers: cutovers} = state) when cutovers == %{}, do: state

  def abort_edge_cutovers(%{conn: conn, edge_cutovers: cutovers} = state) do
    request = request_fun(conn)

    Enum.each(cutovers, fn {stream_name, entry} ->
      EdgeRecordStreamCutover.abort(request, entry.cutover, {:error, :nats_reconnected})
      :global.unregister_name(edge_cutover_lock(stream_name))
    end)

    %{state | edge_cutovers: %{}}
  end

  defp finish_edge_cutover(result, request, conn, config, stream) do
    stream_name = Config.jetstream_stream_name(stream)

    case result do
      :cut_over ->
        ensure_edge_stream(conn, config, stream)
        verify_converted(request, stream_name)

      :already_converted ->
        ensure_edge_stream(conn, config, stream)

      :no_stream ->
        ensure_edge_stream(conn, config, stream)

      {:error, reason} ->
        Logger.error("Edge-record stream cutover failed; retrying next tick",
          stream: stream_name,
          reason: inspect(reason)
        )
    end
  end

  defp edge_cutover_lock(stream_name), do: {EdgeRecordStreamCutover, stream_name}

  defp schedule_edge_cutover_poll(conn, stream_name) do
    Process.send_after(self(), {:edge_cutover_poll, conn, stream_name}, @edge_cutover_poll_ms)
  end

  def request_fun(conn), do: fn topic, payload -> Util.request(conn, topic, payload) end

  defp verify_converted(request, stream_name) do
    case JetstreamConsumer.stream_info(request, stream_name, nil) do
      {:ok, %{"retention" => "workqueue"}, _stored} ->
        Logger.info("Edge-record stream converted to WorkQueue retention", stream: stream_name)

      other ->
        Logger.error("Edge-record stream cut over but not converted; retrying next tick",
          stream: stream_name,
          observed: inspect(other)
        )
    end
  end

  defp ensure_edge_stream(conn, config, stream) do
    case ensure_stream(conn, config, stream) do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.warning("Edge-record stream reconcile failed; retrying next tick",
          stream: Config.jetstream_stream_name(stream),
          reason: inspect(reason)
        )

        {:error, reason}
    end
  end

  @doc """
  Provision the stream. The state stream reconciler owns ordered source
  durables.
  """
  @spec ensure_stream(pid() | atom(), Config.t(), map()) :: :ok | {:error, term()}
  def ensure_stream(conn, %Config{} = config, stream) do
    opts = ensure_opts(config, stream)

    result =
      if telemetry_writer_owns_durable?(stream) do
        JetstreamConsumer.ensure_stream(conn, opts)
      else
        JetstreamConsumer.ensure_durable(conn, opts)
      end

    with {:ok, ensured} <- result do
      ConsumerSetup.validate_resolved_stream(stream, ensured.stream_name)
    end
  catch
    # An unlinked transport can disappear between an API call and its reply.
    :exit, reason -> {:error, {:connection_exit, reason}}
  end

  defp telemetry_writer_owns_durable?(stream) do
    Map.get(stream, :name) in StateStreamSpec.ordered_stream_names()
  end

  @doc false
  # Each ack window belongs to a durable shared by all pulling replicas.
  def ensure_opts(%Config{} = config, stream) do
    flow? = Config.flows_stream_consumer?(stream)

    ack_wait_ns =
      Map.get(stream, :consumer_ack_wait_ns) || config.ack_wait_ns || Config.default_ack_wait_ns()

    max_ack_pending =
      Map.get(stream, :consumer_max_ack_pending) || config.max_ack_pending ||
        Config.default_max_ack_pending()

    [
      stream_name: Config.jetstream_stream_name(stream),
      consumer_name: ConsumerSetup.durable_name(config, stream),
      filter_subject: stream.subject,
      description: "Telemetry consumer for #{stream.name}",
      ack_policy: :explicit,
      ack_wait: ack_wait_ns,
      backoff: StateStreamSpec.source_backoff(ack_wait_ns),
      deliver_policy: Map.get(stream, :consumer_deliver_policy),
      max_ack_pending: max_ack_pending,
      # A storage outage must not exhaust a broker delivery limit.
      # The writer applies the failure policy after processing the message.
      max_deliver: -1,
      inactive_threshold: Map.get(stream, :consumer_inactive_threshold),
      stream_retention: Map.get(stream, :stream_retention),
      stream_storage: Map.get(stream, :stream_storage),
      stream_discard: Map.get(stream, :stream_discard),
      stream_replicas: Map.get(stream, :stream_replicas),
      stream_max_bytes: Map.get(stream, :stream_max_bytes),
      stream_max_age: Map.get(stream, :stream_max_age),
      stream_duplicate_window: Map.get(stream, :stream_duplicate_window),
      # Flow path: never fall back onto `events` (strands durables after rehome).
      allow_stream_fallback: ConsumerSetup.allow_stream_fallback?(stream),
      # A stream a collector may own carries the `event-writer` claim: it is
      # created with that claim, and its shape is reconciled only while the
      # claim is EventWriter's (design D6). Without a claim, a flow stream only
      # merges subjects, as before.
      stream_owner_claim: Map.get(stream, :stream_owner_claim),
      reconcile_stream_shape: Map.get(stream, :reconcile_stream_shape, not flow?),
      ensure_stream: Map.get(stream, :ensure_stream, true)
    ]
  end
end
