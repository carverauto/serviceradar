defmodule ServiceRadar.Jobs.JobScheduleDbTest do
  @moduledoc """
  AshOban reads the job schedules without an actor.
  """

  use ServiceRadar.DataCase, async: false

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Ash.Page
  alias ServiceRadar.Jobs.JobSchedule
  alias ServiceRadar.TestSupport

  require Ash.Query

  @moduletag :integration

  setup_all do
    TestSupport.start_core!()
    :ok
  end

  setup do
    actor = SystemActor.system(:job_schedule_db_test)
    {:ok, actor: actor}
  end

  test "AshOban scheduler read action returns enabled schedules with a nil actor",
       %{actor: actor} do
    # Regression: PR #2713 restricted JobSchedule reads to viewer+, which
    # silently filtered the AshOban scheduler's nil-actor read to zero rows
    # and stopped identity reconciliation from being enqueued. The
    # :identity_reconciliation read action must work without an actor.
    _schedule = ensure_identity_schedule(actor)

    assert {:ok, results} =
             JobSchedule
             |> Ash.Query.for_read(:identity_reconciliation)
             |> Ash.read(actor: nil)
             |> Page.unwrap()

    assert Enum.any?(results, &(&1.job_key == JobSchedule.identity_reconciliation_job_key()))
  end

  defp ensure_identity_schedule(actor) do
    job_key = JobSchedule.identity_reconciliation_job_key()

    case JobSchedule.get_by_job_key(job_key, actor: actor) do
      {:ok, %JobSchedule{} = schedule} ->
        schedule

      _ ->
        JobSchedule
        |> Ash.Changeset.for_create(:create, %{
          job_key: job_key,
          cron: JobSchedule.identity_reconciliation_cron(),
          timezone: "Etc/UTC",
          args: %{},
          enabled: true,
          unique_period_seconds: 300
        })
        |> Ash.create!(actor: actor)
    end
  end
end
