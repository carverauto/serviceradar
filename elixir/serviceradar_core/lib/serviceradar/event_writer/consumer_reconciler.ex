defmodule ServiceRadar.EventWriter.ConsumerReconciler do
  @moduledoc """
  Core coordinator for the Rust telemetry writer's JetStream resources.

  The coordinator provisions shared streams and durables, reports health
  transitions and removes obsolete consumers once every active durable
  is ready. Ordered source durables belong to the state stream reconciler.
  A stream failure retries independently of the other streams.
  """

  use GenServer

  alias ServiceRadar.EventWriter.Config
  alias ServiceRadar.EventWriter.ConsumerReconciler.Provisioning
  alias ServiceRadar.EventWriter.ConsumerSetup
  alias ServiceRadar.EventWriter.LeafSources
  alias ServiceRadar.EventWriter.StreamOwnership
  alias ServiceRadar.NATS.JetstreamConsumer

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

  @doc """
  Starts the reconciler for all provisioned telemetry and flow streams.
  Pass `:config` to override `default_config/0`.
  """
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  @doc "All source streams and their shared JetStream limits."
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

        {:noreply, state |> Provisioning.abort_edge_cutovers() |> ensure_all()}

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
      {:ok, entry} -> {:noreply, Provisioning.poll_edge_cutover(state, stream_name, entry)}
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
  # multi-owner stream the Rust writer consumes and applies the claim rule. It only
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
    request = Provisioning.request_fun(conn)
    %{state | ownership: StreamOwnership.reconcile(state.ownership, request, state.owned_streams)}
  end

  def reconcile_stream_ownership(state), do: state

  @doc false
  defdelegate reconcile_edge_retention(state), to: Provisioning

  @doc false
  defdelegate ensure_stream(conn, config, stream), to: Provisioning

  @doc false
  defdelegate ensure_opts(config, stream), to: Provisioning

  @doc """
  Reconciles hub telemetry stream `sources` against active enrolled edge sites
  and reports source lag health (`ServiceRadar.EventWriter.LeafSources`).
  """
  @spec reconcile_leaf_sources(map()) :: map()
  def reconcile_leaf_sources(%{connected: true, conn: conn} = state) when is_pid(conn) do
    loader = state.leaf_site_loader || (&LeafSources.load_active_edge_sites/0)

    lag_state =
      LeafSources.reconcile(
        Provisioning.request_fun(conn),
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

  defp track_failure(state, stream, reason) do
    {state, attempt} = record_failed(state, stream.name, reason)
    error_logged? = log_failure(state.config, stream, reason, attempt) == :error
    schedule_retry(state.conn, stream.name, attempt)
    entry = %{stream: stream, attempt: attempt, error_logged?: error_logged?}
    %{state | failed: Map.put(state.failed, stream.name, entry)}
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

  defp log_failure(config, stream, reason, attempt) do
    {diagnostic, metadata} = ConsumerSetup.describe_failure(config, stream, reason)
    transient? = ConsumerSetup.transient_reason?(reason)

    cond do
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
    if Provisioning.edge_source_streams(config) == [] do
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
