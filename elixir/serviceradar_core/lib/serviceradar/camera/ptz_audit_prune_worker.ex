defmodule ServiceRadar.Camera.PtzAuditPruneWorker do
  @moduledoc "Removes `ServiceRadar.Camera.PtzAudit` rows older than 90 days, daily."

  use Oban.Worker,
    queue: :maintenance,
    max_attempts: 3,
    unique: [period: :infinity, states: :incomplete]

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Camera.PtzAudit

  require Ash.Query

  # The database clock, because the append-only trigger measures by it too.
  @impl Oban.Worker
  def perform(_job) do
    PtzAudit
    |> Ash.Query.filter(
      fragment("? < (now() AT TIME ZONE 'utc') - interval '90 days'", inserted_at)
    )
    |> Ash.bulk_destroy(:prune, %{},
      actor: SystemActor.system(:camera_ptz_audit_prune),
      strategy: :atomic,
      return_errors?: true
    )
    |> case do
      %Ash.BulkResult{status: :success} -> :ok
      %Ash.BulkResult{errors: errors} -> {:error, errors}
    end
  end
end
