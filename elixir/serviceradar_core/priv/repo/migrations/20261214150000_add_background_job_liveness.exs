defmodule ServiceRadar.Repo.Migrations.AddBackgroundJobLiveness do
  @moduledoc """
  What the background job rescuer and the background job health monitor remember.

  `oban_server_heartbeats` says which servers that run jobs are alive, see
  `ServiceRadar.Jobs.OrphanRescue`. `background_job_health` says when each
  recurring job last completed and which problems are already reported, see
  `ServiceRadar.Jobs.JobHealth`. Both start empty and fill themselves.
  """
  use Ecto.Migration

  def change do
    create table(:oban_server_heartbeats, prefix: "platform", primary_key: false) do
      add :node, :text, primary_key: true
      add :started_at, :utc_datetime_usec, null: false
      add :last_seen, :utc_datetime_usec, null: false
    end

    create table(:background_job_health, prefix: "platform", primary_key: false) do
      add :name, :text, primary_key: true
      add :schedule, :text
      add :interval_seconds, :integer
      add :last_completed_at, :utc_datetime_usec
      add :overdue_at, :utc_datetime_usec
      add :overdue_alert, :text
      add :interruptions, :integer, null: false, default: 0
      add :last_interrupted_at, :utc_datetime_usec
      add :last_interruption, :text
      add :interrupted_alert, :text
    end
  end
end
