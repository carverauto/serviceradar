defmodule ServiceRadar.Accounting.PeriodCloseWorker do
  @moduledoc """
  Oban worker for automated billing period close finalization and retry-safe
  email dispatch of persisted immutable PDF statements for both traffic
  (95th-percentile) and datacenter power (kWh/kW) billing accounts.

  Supported job argument modes (all string keys per Oban Iron Laws):

    * `%{"mode" => "sweep"}` — daily cron sweep that finds every active traffic
      and power billing account whose `billing_day` matches today's UTC day and
      enqueues idempotent per-account close jobs for the completed monthly UTC
      window.
    * `%{"mode" => "close", "account_type" => "traffic" | "power",
        "account_id" => uuid, "period_start" => iso, "period_end" => iso}` —
      finalizes the billing period idempotently and dispatches the statement
      email when `auto_email_on_close` is enabled and not yet dispatched.
    * `%{"mode" => "dispatch_email", "account_type" => "traffic" | "power",
        "period_id" => uuid}` — retry-safe email dispatch for an already closed
      period, skipping cleanly when `email_dispatched_at` is already set.
  """

  use Oban.Worker, queue: :maintenance, max_attempts: 5

  alias ServiceRadar.Accounting.BillingAccount
  alias ServiceRadar.Accounting.PowerBillingAccount
  alias ServiceRadar.Accounting.PowerService
  alias ServiceRadar.Accounting.StatementDispatch
  alias ServiceRadar.Accounting.TrafficService
  alias ServiceRadar.Actors.SystemActor

  require Ash.Query
  require Logger

  @doc """
  Enqueues an idempotent period-close job for a traffic or power account.
  """
  @spec enqueue_close(String.t(), String.t(), DateTime.t(), DateTime.t(), keyword()) ::
          {:ok, Oban.Job.t()} | {:error, term()}
  def enqueue_close(
        account_type,
        account_id,
        %DateTime{} = period_start,
        %DateTime{} = period_end,
        opts \\ []
      )
      when account_type in ["traffic", "power"] and is_binary(account_id) do
    args = %{
      "mode" => "close",
      "account_type" => account_type,
      "account_id" => account_id,
      "period_start" => DateTime.to_iso8601(period_start),
      "period_end" => DateTime.to_iso8601(period_end)
    }

    job =
      new(args,
        unique: [
          period: :infinity,
          keys: [:mode, :account_type, :account_id, :period_start, :period_end]
        ]
      )

    insert_job(job, opts)
  end

  @doc """
  Enqueues a retry-safe statement email dispatch job for a closed traffic or
  power billing period.
  """
  @spec enqueue_email_dispatch(String.t(), String.t(), keyword()) ::
          {:ok, Oban.Job.t()} | {:error, term()}
  def enqueue_email_dispatch(account_type, period_id, opts \\ [])
      when account_type in ["traffic", "power"] and is_binary(period_id) do
    args = %{
      "mode" => "dispatch_email",
      "account_type" => account_type,
      "period_id" => period_id
    }

    job =
      new(args,
        unique: [
          period: :infinity,
          keys: [:mode, :account_type, :period_id]
        ]
      )

    insert_job(job, opts)
  end

  @doc """
  Computes the completed monthly aligned UTC window ending on `today` (00:00:00Z)
  and starting on the same `billing_day` of the previous calendar month (00:00:00Z).
  """
  @spec monthly_window_for_date(Date.t(), pos_integer()) :: {DateTime.t(), DateTime.t()}
  def monthly_window_for_date(%Date{} = today, billing_day)
      when is_integer(billing_day) and billing_day in 1..28 do
    period_end =
      DateTime.new!(
        %Date{year: today.year, month: today.month, day: billing_day},
        ~T[00:00:00],
        "Etc/UTC"
      )

    {prev_year, prev_month} =
      if today.month == 1, do: {today.year - 1, 12}, else: {today.year, today.month - 1}

    period_start =
      DateTime.new!(
        %Date{year: prev_year, month: prev_month, day: billing_day},
        ~T[00:00:00],
        "Etc/UTC"
      )

    {period_start, period_end}
  end

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"mode" => "sweep"} = args}) do
    today = parse_sweep_date(Map.get(args, "date"))
    actor = SystemActor.system(:accounting_period_close)

    with {:ok, traffic_accounts} <- active_accounts_for_day(BillingAccount, today.day, actor),
         {:ok, power_accounts} <- active_accounts_for_day(PowerBillingAccount, today.day, actor) do
      Enum.each(traffic_accounts, fn account ->
        {start_dt, end_dt} = monthly_window_for_date(today, account.billing_day)
        _ = enqueue_close("traffic", account.id, start_dt, end_dt)
      end)

      Enum.each(power_accounts, fn account ->
        {start_dt, end_dt} = monthly_window_for_date(today, account.billing_day)
        _ = enqueue_close("power", account.id, start_dt, end_dt)
      end)

      :ok
    end
  end

  def perform(%Oban.Job{
        args: %{
          "mode" => "dispatch_email",
          "account_type" => account_type,
          "period_id" => period_id
        }
      }) do
    actor = SystemActor.system(:accounting_period_close)
    dispatch_for_period(account_type, period_id, actor, [])
  end

  def perform(%Oban.Job{args: %{"mode" => "close", "account_type" => account_type} = args}) do
    perform_close(
      account_type,
      Map.get(args, "account_id"),
      Map.get(args, "period_start"),
      Map.get(args, "period_end")
    )
  end

  def perform(%Oban.Job{args: %{"power_billing_account_id" => account_id} = args}) do
    perform_close(
      "power",
      account_id,
      Map.get(args, "period_start"),
      Map.get(args, "period_end")
    )
  end

  def perform(%Oban.Job{args: %{"billing_account_id" => account_id} = args}) do
    perform_close(
      "traffic",
      account_id,
      Map.get(args, "period_start"),
      Map.get(args, "period_end")
    )
  end

  @doc false
  def run_close(
        account_type,
        account_id,
        %DateTime{} = start_dt,
        %DateTime{} = end_dt,
        opts \\ []
      )
      when account_type in ["traffic", "power"] do
    actor = Keyword.get(opts, :actor, SystemActor.system(:accounting_period_close))
    finalize_opts = opts |> Keyword.put(:actor, actor) |> Keyword.put(:enqueue_auto_email, false)

    with {:ok, account, period} <-
           finalize_for_type(account_type, account_id, start_dt, end_dt, finalize_opts) do
      maybe_dispatch_email(account, period, Keyword.put(opts, :actor, actor))
    end
  end

  @doc false
  def dispatch_for_period(account_type, period_id, actor, opts \\ [])
      when account_type in ["traffic", "power"] do
    with {:ok, account, period} <- fetch_period_and_account(account_type, period_id, actor) do
      maybe_dispatch_email(account, period, Keyword.put(opts, :actor, actor))
    end
  end

  defp perform_close(account_type, account_id, period_start, period_end) do
    with {:ok, start_dt, _} <- DateTime.from_iso8601(to_string(period_start)),
         {:ok, end_dt, _} <- DateTime.from_iso8601(to_string(period_end)) do
      run_close(account_type, account_id, start_dt, end_dt)
    end
  end

  defp finalize_for_type("traffic", account_id, start_dt, end_dt, opts) do
    with {:ok, account} <- TrafficService.get_account(account_id, opts),
         {:ok, period} <- TrafficService.finalize_period(account, start_dt, end_dt, opts) do
      {:ok, account, period}
    end
  end

  defp finalize_for_type("power", account_id, start_dt, end_dt, opts) do
    with {:ok, account} <- PowerService.get_billing_account(account_id, opts),
         {:ok, period} <- PowerService.finalize_period(account, start_dt, end_dt, opts) do
      {:ok, account, period}
    end
  end

  defp fetch_period_and_account("traffic", period_id, actor) do
    with {:ok, period} <- TrafficService.get_period(period_id, actor: actor),
         {:ok, account} <- TrafficService.get_account(period.billing_account_id, actor: actor) do
      {:ok, account, period}
    end
  end

  defp fetch_period_and_account("power", period_id, actor) do
    with {:ok, period} <- PowerService.get_period(period_id, actor: actor),
         {:ok, account} <-
           PowerService.get_billing_account(period.power_billing_account_id, actor: actor) do
      {:ok, account, period}
    end
  end

  defp maybe_dispatch_email(account, period, opts) do
    if account.auto_email_on_close and account.recipient_emails != [] and
         is_nil(period.email_dispatched_at) do
      dispatch_opts = Keyword.put_new(opts, :notes, "Automated period-close statement delivery.")

      case StatementDispatch.send_statement_email(period, account.recipient_emails, dispatch_opts) do
        {:ok, _audit} -> :ok
        {:error, reason} -> {:error, reason}
      end
    else
      :ok
    end
  end

  defp active_accounts_for_day(resource, day, actor) do
    resource
    |> Ash.Query.filter(status == "active" and billing_day == ^day)
    |> Ash.read(actor: actor)
  end

  defp parse_sweep_date(date_str) when is_binary(date_str) do
    case Date.from_iso8601(date_str) do
      {:ok, date} -> date
      _ -> Date.utc_today()
    end
  end

  defp parse_sweep_date(_), do: Date.utc_today()

  defp insert_job(job, opts) do
    case Keyword.get(opts, :insert_fn) do
      fun when is_function(fun, 1) ->
        fun.(job)

      nil ->
        if oban_running?() do
          Oban.insert(job)
        else
          Logger.debug("Skipping Oban enqueue for accounting period close: Oban not started")
          {:error, :oban_not_running}
        end
    end
  end

  defp oban_running? do
    not is_nil(Process.whereis(Oban))
  end
end
