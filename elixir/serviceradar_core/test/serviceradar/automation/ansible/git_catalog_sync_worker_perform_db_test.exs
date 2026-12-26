defmodule ServiceRadar.Automation.Ansible.GitCatalogSyncWorkerPerformDbTest do
  @moduledoc """
  The catalog sync job, run through its Oban callback against a stored repository.
  """
  use ServiceRadar.DataCase, async: false

  import Ecto.Query

  alias Ash.Seed
  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Automation.Ansible.GitCatalogSyncWorker, as: Worker
  alias ServiceRadar.Automation.Ansible.PlaybookRepository
  alias ServiceRadar.Repo
  alias ServiceRadar.SweepJobs.ObanSupport
  alias ServiceRadar.TestSupport

  @moduletag :integration

  setup_all do
    TestSupport.start_core!()
    :ok
  end

  test "a recorded source failure completes the job and schedules the next run" do
    repo = seed_stale_repository!()

    assert :ok = Worker.perform(%Oban.Job{args: %{"repository_id" => repo.id}})

    assert {:ok, stored} = PlaybookRepository.get_by_id(repo.id, actor: actor())
    assert stored.last_sync_status == :error
    assert stored.last_sync_summary =~ "git_url"
    refute stored.last_sync_summary =~ "git.example.com"

    assert [scheduled] = scheduled_jobs(repo.id)
    assert scheduled.state == "scheduled"
  end

  test "a sync whose outcome the database refuses fails the job and schedules the next run" do
    repo = seed_stale_repository!()
    id = Ecto.UUID.cast!(repo.id)

    Repo.query!("""
    CREATE FUNCTION platform.test_refuse_repository_update() RETURNS trigger
    LANGUAGE plpgsql AS $$ BEGIN RAISE EXCEPTION 'repository update refused'; END $$
    """)

    Repo.query!("""
    CREATE TRIGGER test_refuse_repository_update
    BEFORE UPDATE ON platform.ansible_playbook_repositories
    FOR EACH ROW WHEN (OLD.id = '#{id}'::uuid)
    EXECUTE FUNCTION platform.test_refuse_repository_update()
    """)

    assert {:error, {:sync_not_recorded, reason}} =
             Worker.perform(%Oban.Job{args: %{"repository_id" => repo.id}})

    assert String.ends_with?(reason, "repository update refused")
    refute reason =~ "\n"

    assert {:ok, stored} = PlaybookRepository.get_by_id(repo.id, actor: actor())
    assert stored.last_sync_status == :pending
    assert stored.last_sync_summary == nil

    assert [scheduled] = scheduled_jobs(repo.id)
    assert scheduled.state == "scheduled"
  end

  # Stored before the address rules applied; the resource no longer accepts it.
  defp seed_stale_repository! do
    Seed.seed!(PlaybookRepository, %{
      name: "perform-test-#{System.unique_integer([:positive])}",
      git_url: "http://git.example.com/playbooks.git",
      git_ref: "main",
      sync_interval_seconds: 900
    })
  end

  defp scheduled_jobs(repository_id) do
    Repo.all(
      from(job in Oban.Job,
        where:
          job.worker == ^Oban.Worker.to_string(Worker) and
            fragment("?->>'repository_id'", job.args) == ^repository_id
      ),
      prefix: ObanSupport.prefix()
    )
  end

  defp actor, do: SystemActor.system(:test_git_catalog_sync_perform)
end
