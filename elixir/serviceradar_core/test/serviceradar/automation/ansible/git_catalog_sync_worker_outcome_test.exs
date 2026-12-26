defmodule ServiceRadar.Automation.Ansible.GitCatalogSyncWorkerOutcomeTest do
  @moduledoc """
  What a catalog sync job returns to Oban, and that it always schedules the next run.

  `perform/1` loads the repository and hands it to `sync_and_schedule/2`; these tests
  start from the loaded repository so they need no database.
  """

  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias ServiceRadar.Automation.Ansible.GitCatalogSyncWorker, as: Worker
  alias ServiceRadar.Automation.Ansible.PlaybookRepository

  @moduletag :tmp_dir

  @sha String.duplicate("0", 40)

  setup %{tmp_dir: tmp} do
    base = Path.join(tmp, "catalog")
    File.mkdir_p!(Path.join([base, "repo-1", ".git"]))
    File.write!(Path.join([base, "repo-1", "site.yml"]), "- name: Site play\n  hosts: all\n")

    repo = %PlaybookRepository{
      id: "repo-1",
      git_url: "https://git.example.com/playbooks.git",
      git_ref: "main",
      sync_interval_seconds: 900
    }

    {:ok, base: base, repo: repo}
  end

  test "a recorded successful sync completes the job", %{base: base, repo: repo} do
    assert :ok = run(repo, base, &advertises_main/3, &{:ok, &1})
    assert_scheduled()
  end

  test "a recorded source failure completes the job", %{base: base, repo: repo} do
    assert :ok = run(repo, base, &advertises_nothing/3, &{:ok, &1})
    assert_received {:recorded, %{last_sync_status: :error}}
    assert_scheduled()
  end

  test "a sync whose outcome cannot be recorded fails the job", %{base: base, repo: repo} do
    refuse = fn _args -> {:error, %RuntimeError{message: "write refused"}} end

    for {runner, status} <- [{&advertises_main/3, :ok}, {&advertises_nothing/3, :error}] do
      log =
        capture_log(fn ->
          assert {:error, {:sync_not_recorded, "write refused"}} =
                   run(repo, base, runner, refuse)
        end)

      assert log =~ "repo-1"
      assert_received {:recorded, %{last_sync_status: ^status}}
      assert_scheduled()
    end
  end

  defp assert_scheduled do
    assert_received {:scheduled, %Ecto.Changeset{} = changeset}
    assert Ecto.Changeset.get_field(changeset, :args) == %{"repository_id" => "repo-1"}
  end

  defp run(repo, base, runner, record) do
    test_pid = self()

    Worker.sync_and_schedule(repo,
      actor: nil,
      base_dir: base,
      git_runner: runner,
      upsert_fn: fn args, _opts -> {:ok, args} end,
      record_sync_fn: fn _repo, args, _opts ->
        send(test_pid, {:recorded, args})
        record.(args)
      end,
      available_fun: fn -> true end,
      insert_fun: fn changeset ->
        send(test_pid, {:scheduled, changeset})
        {:ok, %Oban.Job{}}
      end
    )
  end

  defp advertises_main("git", args, _opts) do
    if "ls-remote" in args, do: {"#{@sha}\trefs/heads/main\n", 0}, else: {"", 0}
  end

  defp advertises_nothing("git", _args, _opts), do: {"", 0}
end
