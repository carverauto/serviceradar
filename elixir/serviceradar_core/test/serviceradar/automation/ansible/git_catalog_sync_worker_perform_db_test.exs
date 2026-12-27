defmodule ServiceRadar.Automation.Ansible.GitCatalogSyncWorkerPerformDbTest do
  @moduledoc """
  The catalog sync job, run through its Oban callback against a stored repository.
  """
  use ServiceRadar.DataCase, async: false

  import Ecto.Query

  alias Ash.Seed
  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Automation.Ansible.GitCatalogSyncWorker, as: Worker
  alias ServiceRadar.Automation.Ansible.Playbook
  alias ServiceRadar.Automation.Ansible.PlaybookRepository
  alias ServiceRadar.Repo
  alias ServiceRadar.SweepJobs.ObanSupport
  alias ServiceRadar.TestSupport

  @moduletag :integration

  @sha String.duplicate("0", 40)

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

  @tag :tmp_dir
  test "a cache directory that cannot be created completes the job and schedules one next run",
       %{tmp_dir: tmp} do
    occupied = Path.join(tmp, "occupied")
    File.write!(occupied, "")
    configured = Application.fetch_env(:serviceradar_core, :ansible_catalog_base_dir)

    on_exit(fn ->
      File.rm_rf!(tmp)

      case configured do
        {:ok, dir} -> Application.put_env(:serviceradar_core, :ansible_catalog_base_dir, dir)
        :error -> Application.delete_env(:serviceradar_core, :ansible_catalog_base_dir)
      end
    end)

    unusable = Path.join(occupied, "catalog")
    Application.put_env(:serviceradar_core, :ansible_catalog_base_dir, unusable)
    repo = seed_repository!("https://git.example.com/playbooks.git")

    assert :ok = Worker.perform(%Oban.Job{args: %{"repository_id" => repo.id}})

    assert {:ok, stored} = PlaybookRepository.get_by_id(repo.id, actor: actor())
    assert stored.last_sync_status == :error

    assert stored.last_sync_summary ==
             "git sync failed: the playbook cache directory could not be created: not a directory"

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

  @tag :tmp_dir
  test "a playbook stored from under a linked directory becomes a skipped row", %{tmp_dir: tmp} do
    on_exit(fn -> File.rm_rf!(tmp) end)
    repo = seed_repository!("https://git.example.com/playbooks.git")

    for path <- ["linked/site.yml", "removed/site.yml"] do
      stored = %{repository_id: repo.id, path: path, name: "Site play", parse_status: :ok}
      assert {:ok, _row} = Playbook.upsert_git(stored, actor: actor())
    end

    summary = sync_clone!(repo, tmp, "120000 #{@sha} 0\tlinked" <> <<0>>)
    rows = rows_by_path(repo)

    assert %{parse_status: :error, parse_diagnostics: %{"skipped" => reason}} =
             rows["linked/site.yml"]

    assert %{parse_status: :ok, name: "Site play"} = rows["removed/site.yml"]
    assert summary =~ "linked/site.yml: #{reason}"
  end

  test "the path read returns one repository's paths without the playbook content" do
    repo = seed_repository!("https://git.example.com/playbooks.git")
    other = seed_repository!("https://git.example.com/other.git")
    stored = %{name: "Site play", declared_vars: %{"port" => 8080}, parse_status: :ok}

    [seeded | _] =
      for {repository, fields} <- [
            {repo, %{path: "site.yml"}},
            {repo, %{}},
            {other, %{path: "other.yml"}}
          ] do
        args = stored |> Map.merge(fields) |> Map.put(:repository_id, repository.id)
        assert {:ok, row} = Playbook.upsert_git(args, actor: actor())
        row
      end

    assert {:ok, [row]} = Playbook.list_paths_by_repository(repo.id, actor: actor())
    assert {row.id, row.path} == {seeded.id, "site.yml"}

    unselected =
      Playbook
      |> Ash.Resource.Info.attribute_names()
      |> Enum.reject(&(&1 in [:id, :path]))

    assert unselected != []
    assert Enum.filter(unselected, &Ash.Resource.selected?(row, &1)) == []
  end

  @tag :tmp_dir
  test "a playbook refused for a blank tag is named with the reason", %{tmp_dir: tmp} do
    on_exit(fn -> File.rm_rf!(tmp) end)
    repo = seed_repository!("https://git.example.com/playbooks.git")
    clone = Path.join(tmp, repo.id)
    File.mkdir_p!(clone)
    File.write!(Path.join(clone, "blank.yml"), "- name: Blank tag\n  tags: \"\"\n")
    File.write!(Path.join(clone, "site.yml"), "- name: Site play\n  tags: deploy\n")

    summary = sync_clone!(repo, tmp, "")

    assert Map.keys(rows_by_path(repo)) == ["site.yml"]
    assert summary =~ ~r/not recorded blank\.yml: upsert failed: .*tags/
    refute summary =~ "\n"
    refute summary =~ ".ex:"
  end

  # Syncs the clone under `base` as it is on disk, with `ls_files` as git's listing of it,
  # and returns the stored summary.
  defp sync_clone!(repo, base, ls_files) do
    File.mkdir_p!(Path.join([base, repo.id, ".git"]))

    runner = fn "git", args, _opts ->
      cond do
        "ls-remote" in args -> {"#{@sha}\trefs/heads/main\n", 0}
        "ls-files" in args -> {ls_files, 0}
        true -> {"", 0}
      end
    end

    assert :ok = Worker.sync_repo(repo, actor: actor(), base_dir: base, git_runner: runner)
    assert {:ok, stored} = PlaybookRepository.get_by_id(repo.id, actor: actor())
    assert stored.last_sync_status == :ok
    stored.last_sync_summary
  end

  defp rows_by_path(repo) do
    assert {:ok, rows} = Playbook.list_by_repository(repo.id, actor: actor())
    Map.new(rows, &{&1.path, &1})
  end

  # Stored before the address rules applied; the resource no longer accepts it.
  defp seed_stale_repository!, do: seed_repository!("http://git.example.com/playbooks.git")

  defp seed_repository!(git_url) do
    Seed.seed!(PlaybookRepository, %{
      name: "perform-test-#{System.unique_integer([:positive])}",
      git_url: git_url,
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
