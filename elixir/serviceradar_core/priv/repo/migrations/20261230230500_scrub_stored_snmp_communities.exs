defmodule ServiceRadar.Repo.Migrations.ScrubStoredSnmpCommunities do
  @moduledoc """
  Enqueues the job that redacts SNMP communities in stored rows.

  `ServiceRadar.Observability.SnmpCommunityScrubWorker` rewrites the rows after
  boot, in small pages, once no core node of an earlier release is left. Nothing
  is rewritten here.

  serviceradar:allow-startup-maintenance - `up` only inserts one Oban job. The
  one DELETE, in `down`, removes only that job while it is not running.
  """

  use Ecto.Migration

  @prefix "platform"
  @scrub_worker "ServiceRadar.Observability.SnmpCommunityScrubWorker"

  def up do
    execute("""
    INSERT INTO #{@prefix}.oban_jobs (state, queue, worker, args, max_attempts)
    VALUES ('available', 'maintenance', '#{@scrub_worker}', '{}'::jsonb, 1000)
    """)
  end

  def down do
    execute("""
    DELETE FROM #{@prefix}.oban_jobs
    WHERE worker = '#{@scrub_worker}'
      AND state IN ('available', 'scheduled', 'retryable')
    """)
  end
end
