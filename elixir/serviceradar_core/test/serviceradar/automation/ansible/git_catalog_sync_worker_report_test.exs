defmodule ServiceRadar.Automation.Ansible.GitCatalogSyncWorkerReportTest do
  @moduledoc """
  What a catalog sync reports about the paths it did not import and the git calls that
  failed.
  """

  use ExUnit.Case, async: true

  import ServiceRadar.TestSupport.GitCatalogFixtures

  @moduletag :tmp_dir

  setup %{tmp_dir: tmp} do
    on_exit(fn -> File.rm_rf!(tmp) end)
    {:ok, base: Path.join(tmp, "catalog")}
  end

  test "a link to a directory is reported, with the rows stored from paths under it", %{
    tmp_dir: tmp,
    base: base
  } do
    source = new_source!(tmp)
    File.mkdir_p!(Path.join(source, "playbooks"))
    File.write!(Path.join(source, "playbooks/deploy.yml"), "- name: Deploy play\n")
    File.ln_s!("site.yml", Path.join(source, "first.yml"))
    File.ln_s!("playbooks", Path.join(source, "linked"))
    commit!(source)

    {result, rows, recorded} =
      sync_catalog(base,
        git_runner: git_from(source),
        stored: ["linked/deploy.yml", "linked-before/old.yml", "playbooks/deploy.yml"]
      )

    assert result == :ok

    assert Enum.sort(Map.keys(rows)) ==
             ["first.yml", "linked/deploy.yml", "playbooks/deploy.yml", "site.yml"]

    assert %{name: "Deploy play", parse_status: :ok} = rows["playbooks/deploy.yml"]
    assert %{name: "first", parse_status: :error} = rows["first.yml"]
    assert %{name: "deploy", parse_status: :error} = rows["linked/deploy.yml"]
    assert rows["linked/deploy.yml"].parse_diagnostics == rows["first.yml"].parse_diagnostics

    assert %{"first.yml" => "skipped: " <> reason} = recorded.parse_diagnostics
    assert reason =~ "symbolic link"

    assert recorded.parse_diagnostics ==
             Map.new(["first.yml", "linked", "linked/deploy.yml"], &{&1, "skipped: #{reason}"})

    for path <- ["first.yml", "linked", "linked/deploy.yml"],
        do: assert(recorded.last_sync_summary =~ "#{path}: #{reason}")

    assert recorded.last_sync_summary =~ "synced 2 of 3 playbooks"
  end

  test "a remote that cannot be read is reported with git's message and no credentials", %{
    tmp_dir: tmp,
    base: base
  } do
    source = new_source!(tmp)
    commit!(source)
    test_pid = self()

    observed = fn runner ->
      fn "git", args, opts ->
        send(test_pid, {:stderr_captured, opts[:stderr_to_stdout]})
        runner.("git", args, opts)
      end
    end

    address = "https://deploy:example-token@git.example.com/playbooks.git"
    unreadable = observed.(git_from("/nonexistent-catalog/#{address}"))

    # The first sync clones, the last one fetches into the clone the second one made.
    first = sync_catalog(base, git_runner: unreadable)
    assert {:ok, _rows, _recorded} = sync_catalog(base, git_runner: observed.(git_from(source)))
    last = sync_catalog(base, git_runner: unreadable)

    for {result, rows, recorded} <- [first, last] do
      assert {:error, {:git_failed, _code, reason}} = result
      assert reason =~ "does not appear to be a git repository"
      assert recorded.last_sync_status == :error
      assert recorded.last_sync_summary =~ reason
      assert recorded.parse_diagnostics == %{"git_error" => reason}
      refute inspect({result, recorded}, printable_limit: :infinity) =~ "example-token"
      assert rows == %{}
    end

    # Standard error that is not captured goes to the core process's own.
    assert Enum.uniq(captured_flags([])) == [true]
  end

  test "a file whose row cannot be stored is named with the reason", %{tmp_dir: tmp, base: base} do
    source = new_source!(tmp)
    File.write!(Path.join(source, "refused.yml"), "- name: Refused play\n")
    commit!(source)

    upsert = fn
      %{path: "refused.yml"} -> {:error, %RuntimeError{message: "connection\nclosed"}}
      args -> {:ok, args}
    end

    {result, _rows, recorded} = sync_catalog(base, git_runner: git_from(source), upsert: upsert)

    assert result == :ok
    assert recorded.parse_diagnostics == %{"refused.yml" => "upsert failed: connection closed"}
    assert recorded.last_sync_summary =~ "synced 1 of 2 playbooks"

    assert recorded.last_sync_summary =~
             "not recorded refused.yml: upsert failed: connection closed"
  end

  test "a playbook whose name is not valid UTF-8 is reported under a printable name", %{
    base: base
  } do
    # The names exist only in the index: some file systems refuse to create them.
    repo_dir = Path.join(base, "repo-1")
    init_repository!(repo_dir)
    git!(repo_dir, ["add", "site.yml"])
    blob = repo_dir |> git!(["hash-object", "-w", "site.yml"]) |> String.trim()

    for path <- [
          <<"caf", 0xE9, ".yml">>,
          <<"d", 0xE9, "p/site.yaml">>,
          <<"caf", 0xE9, ".txt">>,
          <<".hidden/caf", 0xE9, ".yml">>
        ],
        do: git!(repo_dir, ["update-index", "--add", "--cacheinfo", "100644,#{blob}," <> path])

    list_index = fn "git", args, opts ->
      if "ls-files" in args,
        do: System.cmd("git", args, opts),
        else: on_disk_git("git", args, opts)
    end

    {result, rows, recorded} = sync_catalog(base, git_runner: list_index)

    assert result == :ok
    assert Map.keys(rows) == ["site.yml"]

    names = [~S("caf\xE9.yml"), ~S("d\xE9p/site.yaml")]
    reason = "the file name is not valid UTF-8"
    assert recorded.parse_diagnostics == Map.new(names, &{&1, "skipped: #{reason}"})
    for name <- names, do: assert(recorded.last_sync_summary =~ "#{name}: #{reason}")
  end

  defp captured_flags(flags) do
    receive do
      {:stderr_captured, flag} -> captured_flags([flag | flags])
    after
      0 -> flags
    end
  end
end
