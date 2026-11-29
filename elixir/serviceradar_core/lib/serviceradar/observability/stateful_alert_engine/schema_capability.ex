defmodule ServiceRadar.Observability.StatefulAlertEngine.SchemaCapability do
  @moduledoc """
  Whether this node's database holds the durable alert-evaluation schema: the
  work, receipt and lane tables and the `fence_alert_rule_admission` trigger.

  The schema is a deployment fact. It changes only when migrations run, yet
  `Rollout.capability/0` asks for it on every EventWriter alert batch and in
  every peer's readiness answer, inside admission. Once a query has confirmed
  it, the answer is kept in `:persistent_term` and later checks read it with no
  database round trip.

  Only a confirmed schema is kept. While the schema is absent or not yet
  confirmed, every check queries the database exactly as before, so a node
  becomes ready as soon as its migrations land. A query that fails changes
  nothing that is kept: a transient database error is not evidence that the
  schema went away.

  This process confirms the schema when it starts and checks it again every
  five minutes, dropping the confirmed answer if the schema is gone. When it is
  not running, checks still work: the first one that finds the schema confirms
  it.
  """

  use GenServer

  alias ServiceRadar.Observability.StatefulAlertEngine.RuntimeMetrics
  alias ServiceRadar.Repo

  require Logger

  @key {__MODULE__, :confirmed}
  @query_timeout_ms 1_000
  @recheck_ms to_timeout(minute: 5)

  @spec start_link(term()) :: GenServer.on_start()
  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc """
  Whether the schema is present: the confirmed answer when there is one,
  otherwise a catalog query, whose positive answer is then kept.
  """
  @spec present?() :: boolean()
  def present? do
    :persistent_term.get(@key, false) or
      case query({__MODULE__, :present?}) do
        {:ok, true} -> confirm()
        _absent_or_failed -> false
      end
  end

  @impl true
  def init(_opts), do: {:ok, nil, {:continue, :check}}

  @impl true
  def handle_continue(:check, state) do
    check()
    Process.send_after(self(), :check, @recheck_ms)
    {:noreply, state}
  end

  @impl true
  def handle_info(:check, state), do: handle_continue(:check, state)

  defp check do
    case query({__MODULE__, :check}) do
      {:ok, true} -> confirm()
      {:ok, false} -> :persistent_term.erase(@key)
      {:error, _reason} -> :ok
    end
  end

  # Writing an unchanged value is a no-op for :persistent_term, so confirming
  # an already confirmed schema costs no global GC pass.
  defp confirm do
    :persistent_term.put(@key, true)
    true
  end

  defp query(caller) do
    maybe_set_process_label(caller)

    case Repo.query(
           """
           SELECT to_regclass('platform.alert_evaluation_work') IS NOT NULL
              AND to_regclass('platform.alert_evaluation_receipts') IS NOT NULL
              AND to_regclass('platform.alert_evaluation_lanes') IS NOT NULL
              AND EXISTS (SELECT 1 FROM pg_trigger
                          WHERE tgname = 'fence_alert_rule_admission' AND NOT tgisinternal)
           """,
           [],
           timeout: @query_timeout_ms,
           telemetry_options: [caller: caller, timeout_ms: @query_timeout_ms]
         ) do
      {:ok, %{rows: [[present?]]}} when is_boolean(present?) ->
        {:ok, present?}

      {:ok, result} ->
        failed(caller, {:unexpected_result, result})

      {:error, reason} ->
        failed(caller, reason)
    end
  rescue
    error -> failed(caller, error)
  catch
    :exit, reason -> failed(caller, {:exit, reason})
  end

  defp failed(caller, reason) do
    RuntimeMetrics.store_failure()

    :telemetry.execute(
      [:serviceradar, :stateful_alert_engine, :capability_query_failed],
      %{count: 1},
      %{caller: caller, reason: reason}
    )

    Logger.warning(
      "Alert evaluation capability query failed (#{inspect(caller)}): " <>
        inspect(reason, limit: 10, printable_limit: 500),
      caller: inspect(caller)
    )

    {:error, reason}
  end

  defp maybe_set_process_label(caller) do
    case Process.info(self(), :registered_name) do
      {:registered_name, []} -> Process.set_label(caller)
      _ -> :ok
    end
  end
end
