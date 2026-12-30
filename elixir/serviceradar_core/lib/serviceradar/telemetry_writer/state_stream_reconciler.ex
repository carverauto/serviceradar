defmodule ServiceRadar.TelemetryWriter.StateStreamReconciler do
  @moduledoc """
  Reconciles `STATE_V1`, `TELEMETRY_DLQ_V1`, `SNMP_TRAPS`, and the shared and
  per-block durable consumer specs declared in
  `ServiceRadar.TelemetryWriter.StateStreamSpec`.

  Reads the active JetStream sizing profile from `:profile`,
  `SERVICERADAR_NATS_JETSTREAM_PROFILE`, or `SERVICERADAR_NATS_PROFILE`, and
  caps replica counts via `:replicas` or `SERVICERADAR_NATS_REPLICAS`. When an
  existing stream needs an update, `StateStreamReconciler.JetStream` limits
  changes to mutable fields and guards `discard: "new"` stream sizes with
  `StateBucketSizing.plan/3`.
  """

  use GenServer

  alias ServiceRadar.Cluster.ClusterStatus
  alias ServiceRadar.NATS.Connection
  alias ServiceRadar.TelemetryWriter.Settings
  alias ServiceRadar.TelemetryWriter.StateStreamReconciler.JetStream
  alias ServiceRadar.TelemetryWriter.StateStreamSpec

  require Logger

  @default_interval_ms to_timeout(minute: 5)
  @default_retry_ms 5_000
  @default_initial_delay_ms 1_000

  defstruct [
    :connect_fun,
    :request_fun,
    :interval_ms,
    :profile,
    :replicas,
    :snmp_traps_max_bytes,
    :reconcile_on_boot,
    reconciled_count: 0,
    last_error: nil
  ]

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  @doc "Runs one reconciliation pass synchronously."
  @spec reconcile(GenServer.server()) :: :ok | {:error, term()}
  def reconcile(server \\ __MODULE__), do: GenServer.call(server, :reconcile, 30_000)

  @doc "Resolves the active JetStream profile from options or environment."
  @spec active_profile(keyword()) :: atom() | String.t()
  def active_profile(opts \\ []) do
    Keyword.get(opts, :profile) ||
      non_blank_env("SERVICERADAR_NATS_JETSTREAM_PROFILE") ||
      non_blank_env("SERVICERADAR_NATS_PROFILE") ||
      :standard
  end

  @doc "Resolves the effective replica count from options or environment."
  @spec active_replicas(atom() | String.t(), keyword()) :: pos_integer()
  def active_replicas(profile, opts \\ []) do
    default_replicas = StateStreamSpec.profile_default_replicas(profile)

    case Keyword.get(opts, :replicas) do
      n when is_integer(n) and n > 0 ->
        n

      _ ->
        case parse_positive_env("SERVICERADAR_NATS_REPLICAS") do
          n when is_integer(n) and n > 0 -> min(default_replicas, n)
          _ -> default_replicas
        end
    end
  end

  @doc """
  Reconciles `STATE_V1`, `TELEMETRY_DLQ_V1`, `SNMP_TRAPS`, and all associated
  shared and per-block durables via `request_fun`.
  """
  @spec reconcile_with((String.t(), binary() -> {:ok, binary()} | {:error, term()}), keyword()) ::
          :ok | {:error, term()}
  def reconcile_with(request_fun, opts \\ []) when is_function(request_fun, 2) do
    profile = active_profile(opts)
    replicas = active_replicas(profile, opts)
    max_bytes = Keyword.get(opts, :max_bytes)

    snmp_max_bytes =
      Keyword.get(opts, :snmp_traps_max_bytes) ||
        parse_positive_env("SERVICERADAR_JS_SNMP_TRAPS_MAX_BYTES")

    state_cfg =
      StateStreamSpec.state_stream_config(
        profile: profile,
        replicas: replicas,
        max_bytes: max_bytes
      )

    dlq_cfg = StateStreamSpec.dlq_stream_config(profile: profile, replicas: replicas)

    candidates_cfg =
      StateStreamSpec.alert_candidates_stream_config(profile: profile, replicas: replicas)

    snmp_cfg =
      StateStreamSpec.snmp_traps_stream_config(
        profile: profile,
        replicas: replicas,
        max_bytes: snmp_max_bytes
      )

    wait = Keyword.get(opts, :ack_wait_ms, 15_000) * 1_000_000
    pull_opts = [ack_wait_ns: wait, max_ack_pending: opts[:max_ack_pending]]

    with :ok <-
           JetStream.ensure_stream(request_fun, StateStreamSpec.health_stream_config(replicas)),
         :ok <- JetStream.ensure_durable(request_fun, StateStreamSpec.health_consumer()),
         :ok <- JetStream.ensure_leases(request_fun, "telemetry_block_leases", replicas),
         :ok <- JetStream.ensure_leases(request_fun, "SERVICERADAR_WRITER_LEASES", replicas),
         :ok <- JetStream.ensure_stream(request_fun, state_cfg),
         :ok <- JetStream.ensure_stream(request_fun, dlq_cfg),
         :ok <- JetStream.ensure_stream(request_fun, candidates_cfg),
         :ok <- JetStream.ensure_stream(request_fun, snmp_cfg),
         :ok <- JetStream.ensure_cutover_marker(request_fun, replicas, opts),
         :ok <- JetStream.prune_legacy_state_v1_consumers(request_fun),
         :ok <- JetStream.ensure_durables(request_fun, StateStreamSpec.all_durable_specs()),
         :ok <- JetStream.prune_legacy_snmp_traps_consumers(request_fun),
         :ok <-
           JetStream.ensure_durables(
             request_fun,
             StateStreamSpec.all_snmp_traps_durable_specs(pull_opts)
           ),
         ordered = StateStreamSpec.ordered_specs(Keyword.merge(opts, pull_opts)),
         {:ok, ordered} <- JetStream.retain_routes(request_fun, ordered),
         :ok <- JetStream.ensure_ordered_subjects(request_fun, ordered),
         :ok <- JetStream.ensure_durables(request_fun, ordered),
         :ok <- maybe_reconcile_anomaly_scorer(request_fun, replicas, pull_opts, opts) do
      JetStream.prune_legacy_source_consumers(request_fun, ordered)
    end
  end

  @doc "Whether `serviceradar-anomaly-scorer` JetStream resources should be provisioned."
  @spec anomaly_scorer_enabled?(keyword()) :: boolean()
  def anomaly_scorer_enabled?(opts \\ []) do
    case Keyword.fetch(opts, :anomaly_scorer_enabled) do
      {:ok, enabled} when is_boolean(enabled) ->
        enabled

      _ ->
        case Application.get_env(:serviceradar_core, :anomaly_scorer_enabled) do
          enabled when is_boolean(enabled) -> enabled
          _ -> env_truthy?("ANOMALY_SCORER_ENABLED")
        end
    end
  end

  defp maybe_reconcile_anomaly_scorer(request_fun, replicas, pull_opts, opts) do
    if anomaly_scorer_enabled?(opts) do
      with :ok <-
             JetStream.ensure_leases(
               request_fun,
               StateStreamSpec.anomaly_scorer_lease_bucket(),
               replicas
             ) do
        JetStream.ensure_durables(
          request_fun,
          StateStreamSpec.all_anomaly_scorer_durable_specs(pull_opts)
        )
      end
    else
      :ok
    end
  end

  @impl true
  def init(opts) do
    interval_ms = Keyword.get(opts, :interval_ms, @default_interval_ms)
    initial_delay_ms = Keyword.get(opts, :initial_delay_ms, @default_initial_delay_ms)
    reconcile_on_boot = Keyword.get(opts, :reconcile_on_boot, true)
    profile = active_profile(opts)

    state = %__MODULE__{
      connect_fun: Keyword.get(opts, :connect_fun, &Connection.get/0),
      request_fun: Keyword.get(opts, :request_fun),
      interval_ms: interval_ms,
      profile: profile,
      replicas: Keyword.get(opts, :replicas),
      snmp_traps_max_bytes: Keyword.get(opts, :snmp_traps_max_bytes),
      reconcile_on_boot: reconcile_on_boot
    }

    if reconcile_on_boot and initial_delay_ms >= 0 do
      Process.send_after(self(), :reconcile, initial_delay_ms)
    end

    {:ok, state}
  end

  @impl true
  def handle_call(:reconcile, _from, state) do
    {result, next_state} = run_reconcile(state)
    {:reply, result, next_state}
  end

  @impl true
  def handle_info(:reconcile, state) do
    {result, next_state} = run_reconcile(state)

    if state.interval_ms > 0 do
      delay =
        if next_state.reconciled_count == 0 or match?({:error, _}, result),
          do: min(state.interval_ms, @default_retry_ms),
          else: state.interval_ms

      Process.send_after(self(), :reconcile, delay)
    end

    {:noreply, next_state}
  end

  def handle_info(_other, state), do: {:noreply, state}

  defp run_reconcile(state) do
    with true <- ClusterStatus.coordinator?(),
         {:ok, request_fun} <- resolve_request_fun(state),
         {:ok, subjects} <- ServiceRadar.TelemetryWriter.OtlpLogSubjects.load(),
         :ok <-
           reconcile_settings(request_fun, Settings.get_settings(),
             otlp_subjects: subjects,
             profile: state.profile,
             replicas: state.replicas,
             snmp_traps_max_bytes: state.snmp_traps_max_bytes
           ) do
      {:ok, %{state | reconciled_count: state.reconciled_count + 1, last_error: nil}}
    else
      false ->
        {:ok, state}

      {:error, reason} = err ->
        Logger.warning("STATE_V1 reconcile deferred", reason: inspect(reason))
        {err, %{state | last_error: reason}}
    end
  end

  def reconcile_settings(_request, {:error, _} = error, _opts), do: error
  def reconcile_settings(request, {:ok, nil}, opts), do: reconcile_with(request, opts)

  def reconcile_settings(request, {:ok, %Settings{} = settings}, opts) do
    reconcile_with(
      request,
      Keyword.merge(opts,
        max_bytes: settings.state_stream_max_bytes,
        ack_wait_ms: settings.ack_wait_ms,
        max_ack_pending: settings.in_flight_budget_messages
      )
    )
  end

  defp resolve_request_fun(%{request_fun: fun}) when is_function(fun, 2), do: {:ok, fun}

  defp resolve_request_fun(%{connect_fun: connect_fun}) when is_function(connect_fun, 0) do
    case connect_fun.() do
      {:ok, conn} ->
        {:ok, fn subject, body -> JetStream.request(conn, subject, body) end}

      {:error, _} = err ->
        err
    end
  catch
    :exit, reason -> {:error, {:nats_connection_died, reason}}
  end

  defp non_blank_env(name) do
    with value when is_binary(value) <- System.get_env(name),
         trimmed when trimmed != "" <- String.trim(value),
         do: trimmed,
         else: (_ -> nil)
  end

  defp parse_positive_env(name) do
    with raw when is_binary(raw) <- non_blank_env(name),
         {n, ""} when n > 0 <- Integer.parse(raw),
         do: n,
         else: (_ -> nil)
  end

  defp env_truthy?(name) do
    case non_blank_env(name) do
      nil -> false
      raw -> String.downcase(raw) in ["true", "1", "yes", "on"]
    end
  end
end
