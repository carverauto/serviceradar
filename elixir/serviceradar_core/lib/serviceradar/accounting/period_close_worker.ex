defmodule ServiceRadar.Accounting.PeriodCloseWorker do
  @moduledoc """
  Oban worker for automated billing period close finalization and optional
  period-close email dispatch of persisted immutable PDF statements.
  """

  use Oban.Worker, queue: :default, max_attempts: 3

  alias ServiceRadar.Accounting.StatementDispatch
  alias ServiceRadar.Accounting.TrafficService
  alias ServiceRadar.Actors.SystemActor

  @impl Oban.Worker
  def perform(%Oban.Job{args: args}) when is_map(args) do
    account_id = Map.get(args, "billing_account_id")
    period_start = Map.get(args, "period_start")
    period_end = Map.get(args, "period_end")
    actor = SystemActor.system(:accounting_period_close)

    with {:ok, start_dt, _} <- DateTime.from_iso8601(to_string(period_start)),
         {:ok, end_dt, _} <- DateTime.from_iso8601(to_string(period_end)),
         {:ok, account} <- TrafficService.get_account(account_id, actor: actor),
         {:ok, period} <- TrafficService.finalize_period(account, start_dt, end_dt, actor: actor) do
      if account.auto_email_on_close and account.recipient_emails != [] and
           is_nil(period.email_dispatched_at) do
        case StatementDispatch.send_statement_email(period, account.recipient_emails,
               actor: actor,
               notes: "Automated period-close statement delivery."
             ) do
          {:ok, _audit} -> :ok
          {:error, reason} -> {:error, reason}
        end
      else
        :ok
      end
    end
  end
end
