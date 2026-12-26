defmodule ServiceRadar.TelemetryWriter.StateStreamReconciler do
  @moduledoc """
  Reconciles `STATE_V1`, `TELEMETRY_DLQ_V1`, and the shared/leased durable
  consumer specs declared in `ServiceRadar.TelemetryWriter.StateStreamSpec`.

  Runs once shortly after boot and periodically thereafter. When NATS is not
  yet available (for example during startup or in database-free unit tests),
  reconciliation logs at debug level and retries cleanly without crashing.
  """

  use GenServer

  alias ServiceRadar.NATS.Connection
  alias ServiceRadar.TelemetryWriter.Settings
  alias ServiceRadar.TelemetryWriter.StateStreamSpec

  require Logger

  @default_interval_ms to_timeout(minute: 5)
  @default_initial_delay_ms 1_000
  @default_timeout_ms 5_000

  defstruct [
    :connect_fun,
    :request_fun,
    :interval_ms,
    :profile,
    :replicas,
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

  @doc "Reconciles `STATE_V1`, `TELEMETRY_DLQ_V1`, and shared durables via `request_fun`."
  @spec reconcile_with((String.t(), binary() -> {:ok, binary()} | {:error, term()}), keyword()) ::
          :ok | {:error, term()}
  def reconcile_with(request_fun, opts \\ []) when is_function(request_fun, 2) do
    profile = Keyword.get(opts, :profile, :standard)
    replicas = Keyword.get(opts, :replicas)
    max_bytes = Keyword.get(opts, :max_bytes)

    state_cfg =
      StateStreamSpec.state_stream_config(
        profile: profile,
        replicas: replicas,
        max_bytes: max_bytes
      )

    dlq_cfg = StateStreamSpec.dlq_stream_config(profile: profile, replicas: replicas)

    with :ok <- ensure_stream(request_fun, state_cfg),
         :ok <- ensure_stream(request_fun, dlq_cfg) do
      specs = StateStreamSpec.all_durable_specs()

      Enum.reduce_while(specs, :ok, fn spec, :ok ->
        case ensure_durable(request_fun, spec) do
          :ok -> {:cont, :ok}
          {:error, _} = err -> {:halt, err}
        end
      end)
    end
  end

  @impl true
  def init(opts) do
    interval_ms = Keyword.get(opts, :interval_ms, @default_interval_ms)
    initial_delay_ms = Keyword.get(opts, :initial_delay_ms, @default_initial_delay_ms)
    reconcile_on_boot = Keyword.get(opts, :reconcile_on_boot, true)

    state = %__MODULE__{
      connect_fun: Keyword.get(opts, :connect_fun, &Connection.get/0),
      request_fun: Keyword.get(opts, :request_fun),
      interval_ms: interval_ms,
      profile: Keyword.get(opts, :profile, :standard),
      replicas: Keyword.get(opts, :replicas),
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
    {_result, next_state} = run_reconcile(state)

    if state.interval_ms > 0 do
      Process.send_after(self(), :reconcile, state.interval_ms)
    end

    {:noreply, next_state}
  end

  def handle_info(_other, state), do: {:noreply, state}

  defp run_reconcile(state) do
    case resolve_request_fun(state) do
      {:ok, request_fun} ->
        max_bytes =
          case Settings.get_settings() do
            {:ok, %{state_stream_max_bytes: mb}} when is_integer(mb) and mb > 0 -> mb
            _ -> nil
          end

        case reconcile_with(request_fun,
               profile: state.profile,
               replicas: state.replicas,
               max_bytes: max_bytes
             ) do
          :ok ->
            {:ok, %{state | reconciled_count: state.reconciled_count + 1, last_error: nil}}

          {:error, reason} = err ->
            Logger.debug("STATE_V1 reconcile deferred", reason: inspect(reason))
            {err, %{state | last_error: reason}}
        end

      {:error, reason} = err ->
        Logger.debug("STATE_V1 reconcile skipped (NATS unavailable)", reason: inspect(reason))
        {err, %{state | last_error: reason}}
    end
  end

  defp resolve_request_fun(%{request_fun: fun}) when is_function(fun, 2), do: {:ok, fun}

  defp resolve_request_fun(%{connect_fun: connect_fun}) when is_function(connect_fun, 0) do
    case connect_fun.() do
      {:ok, conn} ->
        {:ok,
         fn subject, body ->
           case Gnat.request(conn, subject, body, receive_timeout: @default_timeout_ms) do
             {:ok, %{body: resp}} -> {:ok, resp}
             {:error, _} = err -> err
           end
         end}

      {:error, _} = err ->
        err
    end
  catch
    :exit, reason -> {:error, {:nats_connection_died, reason}}
  end

  defp ensure_stream(request_fun, %{name: name} = config) do
    payload = Jason.encode!(config)

    case request_fun.("$JS.API.STREAM.INFO.#{name}", "") do
      {:ok, body} ->
        case Jason.decode(body) do
          {:ok, %{"error" => %{"code" => 404}}} ->
            api_ok(request_fun.("$JS.API.STREAM.CREATE.#{name}", payload))

          {:ok, %{"config" => _}} ->
            :ok

          {:ok, %{"error" => err}} ->
            {:error, {:stream_info_error, name, err}}

          other ->
            {:error, {:invalid_stream_info, name, other}}
        end

      {:error, _} = err ->
        err
    end
  end

  defp ensure_durable(request_fun, %{stream: stream, durable_name: durable} = spec) do
    config = %{
      durable_name: durable,
      filter_subject: spec.filter_subject,
      ack_policy: spec.ack_policy,
      deliver_policy: spec.deliver_policy,
      ack_wait: spec.ack_wait,
      max_deliver: spec.max_deliver,
      backoff: spec.backoff,
      max_ack_pending: spec.max_ack_pending
    }

    subject = "$JS.API.CONSUMER.DURABLE.CREATE.#{stream}.#{durable}"
    api_ok(request_fun.(subject, Jason.encode!(%{stream_name: stream, config: config})))
  end

  defp api_ok({:ok, body}) do
    case Jason.decode(body) do
      {:ok, %{"error" => err}} when not is_nil(err) -> {:error, {:jetstream_api_error, err}}
      {:ok, _} -> :ok
      {:error, reason} -> {:error, {:invalid_jetstream_response, reason}}
    end
  end

  defp api_ok({:error, _} = err), do: err
end
