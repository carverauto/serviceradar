defmodule ServiceRadar.Observability.StatefulAlertEngine.PeerReadiness do
  @moduledoc """
  Cluster-wide check that every connected alert evaluator can take durable work.

  `Rollout.admission_ready/0` refuses admission unless every connected node
  either runs none of the evaluator roles (status handler, telemetry coordination, alert
  consumer) or reports the deployment capability. Each peer answers with one
  call to `readiness/0`, and one deadline covers the whole cohort.

  Admission runs once per ingest batch, so the check is shaped for that rate:

    * A passing result is reused for two seconds while cluster membership is
      unchanged. Any node joining or leaving invalidates it, and a failure is
      never cached, so a refusal is always re-checked.
    * A failing check is retried once after a short pause before admission is
      refused. A peer that stalls briefly (a GC pause, a scheduler hiccup) then
      no longer fails a whole batch, while a peer that is really not ready
      still does.

  A peer that cannot report its role and capability fails admission. The
  caller retains the batch for retry until every evaluator is ready.

  This process owns the cache table. When it is not running, every check
  queries the peers, so the verdict never depends on the cache existing.
  """

  use GenServer

  alias ServiceRadar.Observability.StatefulAlertEngine.Rollout

  @table __MODULE__
  @cache_ttl_ms 2_000
  @deadline_ms 1_500
  @retry_delay_ms 250

  @spec start_link(term()) :: GenServer.on_start()
  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @spec evaluator?() :: boolean()
  def evaluator?, do: Enum.any?(roles(), &(&1 == true))

  defp roles do
    [
      Application.get_env(:serviceradar_core, :status_handler_enabled, false),
      ServiceRadar.TelemetryWriter.Supervisor.enabled?(),
      Rollout.alert_consumer?()
    ]
  end

  @doc "Report this node's evaluator roles and capability in one RPC."
  @spec readiness() :: :not_evaluator | {:evaluator, term()} | :invalid_roles
  def readiness do
    maybe_set_process_label({__MODULE__, :readiness})
    roles = roles()

    cond do
      not Enum.all?(roles, &is_boolean/1) -> :invalid_roles
      Enum.any?(roles) -> {:evaluator, Rollout.capability()}
      true -> :not_evaluator
    end
  end

  @doc "`:ok` when every connected peer is ready for durable alert admission."
  @spec check() :: :ok | {:error, :alert_evaluation_peer_not_ready}
  def check do
    case attempt() do
      :ok ->
        :ok

      {:error, _} ->
        Process.sleep(@retry_delay_ms)
        attempt()
    end
  end

  @impl true
  def init(_opts) do
    :ets.new(@table, [:set, :public, :named_table, read_concurrency: true])
    {:ok, %{}}
  end

  defp attempt do
    peers = Enum.sort(Node.list())

    if cached?(peers) do
      :ok
    else
      with :ok <- query(peers), do: remember(peers)
    end
  end

  defp query(peers) do
    expected = Rollout.capability_name()

    peers
    |> :erpc.multicall(__MODULE__, :readiness, [], @deadline_ms)
    |> Enum.all?(fn
      {:ok, :not_evaluator} -> true
      {:ok, {:evaluator, {:ok, ^expected}}} -> true
      _ -> false
    end)
    |> if(do: :ok, else: {:error, :alert_evaluation_peer_not_ready})
  catch
    _, _ -> {:error, :alert_evaluation_peer_not_ready}
  end

  defp cached?(peers) do
    with tid when tid != :undefined <- :ets.whereis(@table),
         [{:ready, ^peers, expires_at}] <- :ets.lookup(tid, :ready) do
      expires_at > now_ms()
    else
      _ -> false
    end
  end

  defp remember(peers) do
    case :ets.whereis(@table) do
      :undefined -> :ok
      tid -> :ets.insert(tid, {:ready, peers, now_ms() + @cache_ttl_ms})
    end

    :ok
  end

  defp now_ms, do: System.monotonic_time(:millisecond)

  defp maybe_set_process_label(caller) do
    case Process.info(self(), :registered_name) do
      {:registered_name, []} -> Process.set_label(caller)
      _ -> :ok
    end
  end
end
