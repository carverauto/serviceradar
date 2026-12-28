defmodule ServiceRadar.EventWriter.ConsumerReconciler do
  @moduledoc """
  The single owner of EventWriter's JetStream streams and durable consumers.

  Every core replica runs EventWriter workers that bind the same durables (see
  `ServiceRadar.EventWriter.Producer`). Anything that changes the server runs
  here instead, once per deployment, under the coordinator:

    * creating each configured stream and durable, and reconciling their
      shape and consumer config (`ServiceRadar.NATS.JetstreamConsumer.ensure_durable/2`);
    * deleting retired durables once every live durable is up;
    * the stream ownership reconcile timer (`ServiceRadar.EventWriter.StreamOwnership`);
    * the stream health event on a durable's transition to degraded and back.

  Replicas that each did this would race one another's `STREAM.UPDATE`s, keep
  one ownership grace-period clock each, record one health event per replica and,
  during a rolling deploy, fight over a durable's config.

  A durable's `max_ack_pending` is the per-worker value times the number of
  pipelines bound to it (`Config.consumers_per_durable/2`), so each worker keeps
  the in-flight budget one EventWriter had before and its warehouse batches still
  fill to half of it.

  Setup runs on every (re)connect. A stream that fails is retried on its own
  with backoff while the others stay up.
  """

  use GenServer

  alias Gnat.Jetstream.API.Util
  alias ServiceRadar.EventWriter.Config
  alias ServiceRadar.EventWriter.ConsumerSetup
  alias ServiceRadar.EventWriter.EdgeRecordStreamCutover
  alias ServiceRadar.EventWriter.LeafSources
  alias ServiceRadar.EventWriter.StreamOwnership
  alias ServiceRadar.NATS.JetstreamConsumer
  alias ServiceRadar.TelemetryWriter.StateStreamSpec

  require Logger

  defstruct [
    :config,
    :conn,
    :monitor,
    :stream_health,
    :ownership,
    :owned_streams,
    :leaf_site_loader,
    connected: false,
    connect_failures: 0,
    failed: %{},
    degraded: %{},
    edge_cutovers: %{},
    leaf_source_lag_state: %{}
  ]

  @edge_cutover_poll_ms 1_000

  @doc """
  Starts the reconciler. `config` is the EventWriter config whose streams it
  owns (every stream of the worker and flow pipelines); it defaults to
  `default_config/0`.
  """
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  @doc "Every stream any EventWriter pipeline consumes, under the worker pipelines' settings."
  @spec default_config() :: Config.t()
  def default_config do
    config = Config.load()
    flow = Config.load_flow()
    %{config | streams: config.streams ++ flow.streams}
  end

  @doc "Whether every configured durable is set up."
  @spec status(GenServer.server()) :: map()
  def status(server \\ __MODULE__) do
    GenServer.call(server, :status, 1_000)
  catch
    :exit, _ -> %{running: false, connected: false, ready: false, failed_streams: []}
  end

  @impl true
  def init(opts) do
    config = Keyword.get_lazy(opts, :config, &default_config/0)

    state = %__MODULE__{
      config: config,
      stream_health:
        Application.get_env(
          :serviceradar_core,
          :event_writer_stream_health,
          ServiceRadar.EventWriter.StreamHealth
        ),
      # First-seen-unclaimed times live here, so a restart starts the grace
      # period again: that delays a claim and never makes one early.
      ownership: StreamOwnership.new(grace_period_ms: config.ownership_grace_period_ms),
      owned_streams: StreamOwnership.watched_streams(config.streams),
      leaf_site_loader:
        Keyword.get(opts, :leaf_site_loader, &LeafSources.load_active_edge_sites/0)
    }

    send(self(), :connect)
    schedule_ownership_reconcile(state)
    schedule_edge_retention_reconcile(state)
    schedule_leaf_source_reconcile(state)
    {:ok, state}
  end

  @impl true
  def handle_call(:status, _from, state) do
    failed = Map.keys(state.failed)
    registry = ServiceRadar.TelemetryWriter.HealthRegistry

    writer =
      if Process.whereis(registry) do
        registry.summary()
      end

    {:reply,
     %{
       running: true,
       connected: state.connected,
       ready: state.connected and failed == [],
       telemetry_writer: writer,
       failed_streams: failed
     }, state}
  end

  @impl true
  def handle_info(:connect, state) do
    case ConsumerSetup.open(state.config.nats) do
      {:ok, conn, monitor} ->
        Logger.info("EventWriter consumer reconciler connected to NATS JetStream")

        state = %{
          state
          | conn: conn,
            monitor: monitor,
            connected: true,
            connect_failures: 0,
            failed: %{}
        }

        {:noreply, state |> abort_edge_cutovers() |> ensure_all()}

      {:error, reason} ->
        failures = state.connect_failures + 1
        delay = ConsumerSetup.retry_delay(failures)

        Logger.warning(
          "EventWriter consumer reconciler NATS connection failed: #{inspect(reason)}, " <>
            "retrying in #{delay}ms"
        )

        Process.send_after(self(), :connect, delay)
        {:noreply, %{state | connect_failures: failures}}
    end
  end

  # The message names the connection it was scheduled for, so a retry left over
  # from before a reconnect is dropped: the reconnect set up every stream again.
  def handle_info({:retry_stream, conn, name}, %{conn: conn, connected: true} = state) do
    case Map.fetch(state.failed, name) do
      {:ok, entry} -> {:noreply, retry_stream(state, name, entry)}
      :error -> {:noreply, state}
    end
  end

  def handle_info({:retry_stream, _stale_conn, _name}, state), do: {:noreply, state}

  # One drain check per message, so the mailbox (NATS :DOWN, status calls) is
  # served while a sealed edge stream drains. A poll scheduled for an earlier
  # connection is dropped: the reconnect unsealed that cutover.
  def handle_info({:edge_cutover_poll, conn, stream_name}, %{conn: conn, connected: true} = state) do
    case Map.fetch(state.edge_cutovers, stream_name) do
      {:ok, entry} -> {:noreply, poll_edge_cutover(state, stream_name, entry)}
      :error -> {:noreply, state}
    end
  end

  def handle_info({:edge_cutover_poll, _stale_conn, _stream_name}, state), do: {:noreply, state}

  def handle_info({:DOWN, monitor, :process, pid, reason}, %{monitor: monitor} = state) do
    {outcome, failures, delay} =
      ConsumerSetup.reconnect_after_down(pid, reason, state.connect_failures)

    case outcome do
      :planned ->
        Logger.debug(
          "EventWriter consumer reconciler NATS session grant expired; reconnecting to " <>
            "re-authenticate"
        )

      :failed ->
        Logger.warning(
          "EventWriter consumer reconciler NATS connection exited: #{inspect(reason)}, " <>
            "reconnecting in #{delay}ms"
        )
    end

    Process.send_after(self(), :connect, delay)

    {:noreply,
     %{
       state
       | conn: nil,
         monitor: nil,
         connected: false,
         connect_failures: failures,
         failed: %{}
     }}
  end

  # The ownership reconcile timer (design D6 of update-jetstream-storage-budget):
  # a periodic tick, separate from the per-stream retries, that re-reads every
  # multi-owner stream EventWriter consumes and applies the claim rule. It only
  # issues STREAM.INFO / STREAM.UPDATE and never touches a consumer. Skipped
  # while disconnected: the tracker keeps its first-seen times, so the grace
  # period is measured across the outage.
  def handle_info(:ownership_reconcile, state) do
    state = reconcile_stream_ownership(state)
    schedule_ownership_reconcile(state)
    {:noreply, state}
  end

  # The edge-retention tick, on its own timer but the same interval: edge source
  # streams are not multi-owner watches, so without this their shape would
  # converge only at (re)connect. Skipped while disconnected.
  def handle_info(:edge_retention_reconcile, state) do
    state = reconcile_edge_retention(state)
    schedule_edge_retention_reconcile(state)
    {:noreply, state}
  end

  # Reconciles hub telemetry stream `sources` against active enrolled edge sites
  # and reports per-source replication lag/stall health via StreamHealth.
  def handle_info(:leaf_source_reconcile, state) do
    state = reconcile_leaf_sources(state)
    schedule_leaf_source_reconcile(state)
    {:noreply, state}
  end

  def handle_info(_message, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state), do: ConsumerSetup.close(state.conn)

  @doc false
  def reconcile_stream_ownership(%{owned_streams: owned} = state) when owned == %{}, do: state

  def reconcile_stream_ownership(%{connected: true, conn: conn} = state) when is_pid(conn) do
    request = request_fun(conn)
    %{state | ownership: StreamOwnership.reconcile(state.ownership, request, state.owned_streams)}
  end

  def reconcile_stream_ownership(state), do: state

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

  @doc """
  Reconciles hub telemetry stream `sources` against active enrolled edge sites
  and reports source lag health (`ServiceRadar.EventWriter.LeafSources`).
  """
  @spec reconcile_leaf_sources(map()) :: map()
  def reconcile_leaf_sources(%{connected: true, conn: conn} = state) when is_pid(conn) do
    loader = state.leaf_site_loader || (&LeafSources.load_active_edge_sites/0)

    lag_state =
      LeafSources.reconcile(
        request_fun(conn),
        loader,
        state.stream_health,
        state.leaf_source_lag_state || %{}
      )

    %{state | leaf_source_lag_state: lag_state}
  end

  def reconcile_leaf_sources(state), do: state

  @doc false
  @spec build_leaf_sources(String.t(), [map()]) :: [map()]
  defdelegate build_leaf_sources(stream_name, edge_sites), to: LeafSources

  defp edge_source_streams(config) do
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

  defp poll_edge_cutover(%{conn: conn, config: config} = state, stream_name, entry) do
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
  defp abort_edge_cutovers(%{edge_cutovers: cutovers} = state) when cutovers == %{}, do: state

  defp abort_edge_cutovers(%{conn: conn, edge_cutovers: cutovers} = state) do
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

  defp request_fun(conn), do: fn topic, payload -> Util.request(conn, topic, payload) end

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
  Creates or reconciles the stream and durable of one configured stream.

  When the Rust telemetry writer is the sole active writer, ordered source
  durables are owned by `ServiceRadar.TelemetryWriter.StateStreamReconciler`,
  so this reconciler only ensures the underlying stream exists and leaves its
  consumers untouched.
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
    ServiceRadar.TelemetryWriter.Supervisor.enabled?() and
      not Config.enabled?() and
      Map.get(stream, :name) in StateStreamSpec.ordered_stream_names()
  end

  @doc false
  # The durable config a stream gets. `max_ack_pending` is per worker: the
  # durable's server-side ceiling is that times the pipelines bound to it.
  def ensure_opts(%Config{} = config, stream) do
    flow? = Config.flows_stream_consumer?(stream)

    ack_wait_ns =
      Map.get(stream, :consumer_ack_wait_ns) || config.ack_wait_ns || Config.default_ack_wait_ns()

    per_worker_max_ack_pending =
      Map.get(stream, :consumer_max_ack_pending) || config.max_ack_pending ||
        Config.default_max_ack_pending()

    [
      stream_name: Config.jetstream_stream_name(stream),
      consumer_name: ConsumerSetup.durable_name(config, stream),
      filter_subject: stream.subject,
      description: "EventWriter consumer for #{stream.name}",
      ack_policy: :explicit,
      ack_wait: ack_wait_ns,
      backoff: StateStreamSpec.source_backoff(ack_wait_ns),
      deliver_policy: Map.get(stream, :consumer_deliver_policy),
      deliver_policy_if_absent: Map.get(stream, :consumer_deliver_policy_if_absent),
      max_ack_pending: per_worker_max_ack_pending * Config.consumers_per_durable(config, stream),
      # Unlimited: the broker counts deliveries, not failures, so its limit also ends a
      # message that only waited out a store outage. `Pipeline` applies the stream's limit.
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
      # Legacy events drain consumers must not create/reshape the shared stream.
      ensure_stream: Map.get(stream, :ensure_stream, true)
    ]
  end

  @doc false
  # Sets up every configured stream on the current connection.
  def ensure_all(%{config: config} = state) do
    state =
      Enum.reduce(config.streams, state, fn stream, acc ->
        case ensure_stream(acc.conn, config, stream) do
          :ok ->
            record_recovered(acc, stream.name)

          {:error, reason} ->
            track_failure(acc, stream, reason)
        end
      end)

    maybe_retire(state)
  end

  # A best-effort stream is a backlog drain, not part of the live pipeline: a
  # failure is logged and set up again on the next connect, never retried on a
  # timer and never holding back retirement.
  defp track_failure(state, stream, reason) do
    if Map.get(stream, :best_effort, false) do
      log_failure(state.config, stream, reason, nil)
      state
    else
      {state, attempt} = record_failed(state, stream.name, reason)
      error_logged? = log_failure(state.config, stream, reason, attempt) == :error
      schedule_retry(state.conn, stream.name, attempt)
      entry = %{stream: stream, attempt: attempt, error_logged?: error_logged?}
      %{state | failed: Map.put(state.failed, stream.name, entry)}
    end
  end

  defp retry_stream(state, name, %{stream: stream} = entry) do
    case ensure_stream(state.conn, state.config, stream) do
      :ok ->
        Logger.info("EventWriter durable set up after retry",
          consumer: name,
          failed_attempts: entry.attempt
        )

        state
        |> record_recovered(name)
        |> Map.update!(:failed, &Map.delete(&1, name))
        |> maybe_retire()

      {:error, reason} ->
        {state, next} = record_failed(state, name, reason)
        entry = log_retry_failure(state.config, %{entry | attempt: next}, reason)
        schedule_retry(state.conn, name, next)
        %{state | failed: Map.put(state.failed, name, entry)}
    end
  end

  # A failure is logged as an error once: on its first attempt, unless it is a transient NATS
  # condition (`ConsumerSetup.transient_reason?/1`), which is an error only on the attempt that
  # crosses its bound or once it turns into a failure that is not transient. Every other retry
  # that still fails is a warning.
  defp log_retry_failure(config, %{stream: stream, attempt: attempt} = entry, reason) do
    if Map.get(entry, :error_logged?, true) do
      log_still_failing(stream, attempt, reason)
      entry
    else
      %{entry | error_logged?: log_failure(config, stream, reason, attempt) == :error}
    end
  end

  # A retired durable is deleted only once every live durable is up, since the
  # one still failing may be its replacement.
  defp maybe_retire(%{failed: failed} = state) when failed == %{} do
    retire_consumers(state.conn, state.config.retired_consumers)
    state
  end

  defp maybe_retire(state), do: state

  # Best effort: a retired durable holds no work anyone needs, so failing to
  # delete it is logged and retried on the next connect, never fatal.
  defp retire_consumers(conn, retired) do
    Enum.each(retired, fn %{stream_name: stream_name, consumer_name: consumer_name} ->
      case JetstreamConsumer.delete_durable(conn, stream_name, consumer_name) do
        {:ok, :deleted} ->
          Logger.info(
            "EventWriter deleted retired JetStream consumer #{stream_name}/#{consumer_name}",
            stream: stream_name,
            durable: consumer_name
          )

        {:ok, :absent} ->
          :ok

        {:error, reason} ->
          Logger.warning(
            "EventWriter could not delete retired JetStream consumer " <>
              "#{stream_name}/#{consumer_name}: #{inspect(reason)}",
            stream: stream_name,
            durable: consumer_name,
            reason: inspect(reason)
          )
      end
    end)
  end

  # Health is transition-based and survives reconnects: `degraded` maps a stream
  # to its consecutive failed attempts and is only cleared when it sets up, so a
  # reconnect neither repeats a degraded event nor leaves a recovered stream
  # reported as degraded.
  defp record_failed(state, name, reason) do
    attempt = Map.get(state.degraded, name, 0) + 1
    state.stream_health.consumer_setup_failed(name, reason, attempt)
    {%{state | degraded: Map.put(state.degraded, name, attempt)}, attempt}
  end

  defp record_recovered(state, name) do
    case Map.pop(state.degraded, name) do
      {nil, _degraded} ->
        state

      {attempts, degraded} ->
        state.stream_health.consumer_setup_recovered(name, attempts)
        %{state | degraded: degraded}
    end
  end

  # Returns the level it logged at. `attempt` is nil for a best-effort stream.
  defp log_failure(config, stream, reason, attempt) do
    {diagnostic, metadata} = ConsumerSetup.describe_failure(config, stream, reason)
    transient? = ConsumerSetup.transient_reason?(reason)

    cond do
      Map.get(stream, :best_effort, false) ->
        Logger.warning("EventWriter skipping best-effort drain consumer " <> diagnostic, metadata)
        :warning

      transient? and ConsumerSetup.transient_within_bound?(attempt) ->
        Logger.warning(
          "EventWriter durable consumer not set up while NATS restarts or moves a leader; " <>
            "retrying " <> diagnostic,
          [{:attempt, attempt} | metadata]
        )

        :warning

      transient? and not ConsumerSetup.transient_bound_crossed?(attempt) ->
        log_still_failing(stream, attempt, reason)
        :warning

      true ->
        if transient?,
          do: ConsumerSetup.report_transient_bound_exceeded(stream.name, attempt, reason)

        Logger.error("Failed to initialize EventWriter durable consumer " <> diagnostic, metadata)
        :error
    end
  end

  defp log_still_failing(stream, attempt, reason) do
    Logger.warning("EventWriter durable setup still failing; retrying this stream only",
      consumer: stream.name,
      attempt: attempt,
      retry_in_ms: ConsumerSetup.retry_delay(attempt),
      reason: inspect(reason)
    )
  end

  defp schedule_retry(conn, name, attempt) do
    Process.send_after(self(), {:retry_stream, conn, name}, ConsumerSetup.retry_delay(attempt))
  end

  defp schedule_ownership_reconcile(%{owned_streams: owned}) when owned == %{}, do: :ok

  defp schedule_ownership_reconcile(%{config: config}) do
    interval =
      config.ownership_reconcile_interval_ms || Config.default_ownership_reconcile_interval_ms()

    Process.send_after(self(), :ownership_reconcile, interval)
  end

  defp schedule_edge_retention_reconcile(%{config: config} = state) do
    if edge_source_streams(config) == [] do
      :ok
    else
      interval =
        config.ownership_reconcile_interval_ms || Config.default_ownership_reconcile_interval_ms()

      Process.send_after(self(), :edge_retention_reconcile, interval)
    end

    state
  end

  defp schedule_leaf_source_reconcile(%{config: config}) do
    interval =
      config.ownership_reconcile_interval_ms || Config.default_ownership_reconcile_interval_ms()

    Process.send_after(self(), :leaf_source_reconcile, interval)
  end
end
