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

    lookup = make_ref()

    {result, rows, recorded} =
      sync_catalog(base,
        git_runner: git_from(source),
        stored: ["linked/deploy.yml", "linked-before/old.yml", "playbooks/deploy.yml"],
        lookup_ref: lookup
      )

    assert result == :ok
    assert_received {:stored_rows_read, ^lookup}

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

  test "a failed clone or fetch records git's failure lines without credentials", %{
    tmp_dir: tmp,
    base: base
  } do
    source = new_source!(tmp)
    commit!(source)
    test_pid = self()

    # Trace and progress lines ahead of the cause fill more than the 200-character bound.
    trace =
      for n <- 1..4,
          do: "12:00:0#{n}.000000 run-command.c:654       trace: run_command: git-remote-https\n"

    fatal =
      "fatal: unable to access " <>
        "'https://deploy:example-token@git.example.com/playbooks.git/': " <>
        "Could not resolve host: git.example.com"

    failing = fn command, output ->
      real = git_from(source)

      fn "git", args, opts ->
        send(test_pid, {:git_call, Enum.at(args, 2), opts[:stderr_to_stdout]})
        if command in args, do: {output, 128}, else: real.("git", args, opts)
      end
    end

    clone_output = Enum.join(trace) <> "Cloning into 'repo-1'...\n" <> fatal <> "\n"

    fetch_output =
      "warning: redirecting to https://deploy:example-token@git.example.com/moved.git/\n" <>
        "remote: Counting objects:  50% (1/2)\rremote: Counting objects: 100% (2/2)\n" <>
        fatal <> "\n"

    expected =
      "fatal: unable to access '<credentials>@git.example.com/playbooks.git/': " <>
        "Could not resolve host: git.example.com"

    clone_failed = sync_catalog(base, git_runner: failing.("clone", clone_output))
    clone_calls = git_calls([])
    assert {:ok, _rows, _recorded} = sync_catalog(base, git_runner: git_from(source))
    fetch_failed = sync_catalog(base, git_runner: failing.("fetch", fetch_output))
    fetch_calls = git_calls([])

    assert Enum.map(clone_calls, &elem(&1, 0)) == ["ls-remote", "clone"]
    assert Enum.map(fetch_calls, &elem(&1, 0)) == ["remote", "ls-remote", "fetch"]

    for {result, rows, recorded} <- [clone_failed, fetch_failed] do
      assert {:error, {:git_failed, 128, ^expected}} = result
      assert recorded.last_sync_status == :error
      assert recorded.last_sync_summary == "git sync failed: " <> expected
      assert recorded.parse_diagnostics == %{"git_error" => expected}
      assert rows == %{}
    end

    # Standard error that is not captured goes to the core process's own.
    assert Enum.uniq(for({_command, flag} <- clone_calls ++ fetch_calls, do: flag)) == [true]
  end

  test "a failure message keeps its cause whatever the length of an address", %{base: base} do
    url = "https://git.example.com/" <> String.duplicate("team-playbooks/", 20) <> "site.git"
    mirror = "https://mirror.example.com/" <> String.duplicate("cache/", 50) <> "site.git/"
    assert String.length(url) > 300

    clone_failing = fn output ->
      fn "git", args, _opts ->
        cond do
          "ls-remote" in args -> {"#{String.duplicate("0", 40)}\trefs/heads/main\n", 0}
          "clone" in args -> {output, 128}
        end
      end
    end

    resolve = "Could not resolve host: git.example.com"
    certificate = "SSL certificate problem: unable to get local issuer certificate"
    not_resolved = "Cloning into 'repo-1'...\nfatal: unable to access '#{url}/': #{resolve}\n"
    untrusted = "fatal: unable to access '#{mirror}': #{certificate}\n"

    {result, _rows, _recorded} =
      sync_catalog(base, git_url: url, git_runner: clone_failing.(not_resolved))

    assert {:error, {:git_failed, 128, reason}} = result
    assert reason == "fatal: unable to access '<repository>': " <> resolve

    {result, _rows, recorded} =
      sync_catalog(base, git_url: url, git_runner: clone_failing.(untrusted))

    assert {:error, {:git_failed, 128, reason}} = result
    assert String.length(reason) == 200
    assert String.starts_with?(reason, "...")
    assert String.ends_with?(reason, certificate)
    assert recorded.parse_diagnostics == %{"git_error" => reason}
  end

  test "a stored playbook that became a link the walk cannot reach becomes an error row", %{
    tmp_dir: tmp,
    base: base
  } do
    source = new_source!(tmp)
    File.mkdir_p!(Path.join(source, "plays"))
    File.ln_s!("../site.yml", Path.join(source, "plays/site.yml"))
    commit!(source)
    assert {:ok, _rows, _recorded} = sync_catalog(base, git_runner: git_from(source))

    plays = Path.join([base, "repo-1", "plays"])
    File.rm_rf!(plays)
    File.write!(plays, "")

    lookup = make_ref()

    {result, rows, recorded} =
      sync_catalog(base,
        git_runner: &index_on_disk/3,
        stored: ["plays/site.yml"],
        lookup_ref: lookup
      )

    assert result == :ok
    assert_received {:stored_rows_read, ^lookup}
    assert Enum.sort(Map.keys(rows)) == ["plays/site.yml", "site.yml"]
    reason = "a symbolic link in the repository"

    assert %{
             name: "site",
             parse_status: :error,
             parse_diagnostics: %{"skipped" => ^reason},
             tags: [],
             metadata: %{}
           } = rows["plays/site.yml"]

    assert recorded.parse_diagnostics == %{"plays/site.yml" => "skipped: " <> reason}

    assert recorded.last_sync_summary ==
             "synced 1 of 1 playbooks; skipped plays/site.yml: " <> reason
  end

  test "a tracked playbook under a directory the walk cannot list is reported", %{
    tmp_dir: tmp,
    base: base
  } do
    source = new_source!(tmp)
    File.mkdir_p!(Path.join(source, "plays"))
    File.write!(Path.join(source, "plays/site.yml"), "- name: Nested play\n")
    commit!(source)
    assert {:ok, _rows, _recorded} = sync_catalog(base, git_runner: git_from(source))

    # Permissions do not stop a root test runner from listing a directory, so the
    # directory is replaced by a file while the index still lists the path under it.
    plays = Path.join([base, "repo-1", "plays"])
    File.rm_rf!(plays)
    File.write!(plays, "")

    lookup = make_ref()

    {result, rows, recorded} =
      sync_catalog(base,
        git_runner: &index_on_disk/3,
        stored: ["plays/site.yml"],
        lookup_ref: lookup
      )

    assert result == :ok
    refute_received {:stored_rows_read, ^lookup}
    assert Map.keys(rows) == ["site.yml"]

    assert recorded.parse_diagnostics == %{
             "plays/site.yml" => "skipped: the file could not be read"
           }

    assert recorded.last_sync_summary ==
             "synced 1 of 1 playbooks; skipped plays/site.yml: the file could not be read"
  end

  test "a playbook refused for a blank tag is named with the inner reason", %{
    tmp_dir: tmp,
    base: base
  } do
    source = new_source!(tmp)
    File.write!(Path.join(source, "blank.yml"), "- name: Blank tag\n  tags: \"\"\n")
    commit!(source)

    blank_tag =
      Ash.Error.Invalid.exception(
        errors: [Ash.Error.Changes.InvalidAttribute.exception(field: :tags, message: "is blank")]
      )

    upsert = fn args -> if "" in args.tags, do: {:error, blank_tag}, else: {:ok, args} end

    {result, _rows, recorded} = sync_catalog(base, git_runner: git_from(source), upsert: upsert)

    assert result == :ok
    assert %{"blank.yml" => "upsert failed: " <> reason} = recorded.parse_diagnostics
    assert reason =~ "tags"
    assert reason =~ "is blank"
    refute reason =~ "\n"
    assert recorded.last_sync_summary =~ "synced 1 of 2 playbooks"
    assert recorded.last_sync_summary =~ "not recorded blank.yml: upsert failed: #{reason}"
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

    lookup = make_ref()

    {result, rows, recorded} =
      sync_catalog(base, git_runner: &index_on_disk/3, lookup_ref: lookup)

    assert result == :ok
    refute_received {:stored_rows_read, ^lookup}
    assert Map.keys(rows) == ["site.yml"]

    names = [~S("caf\xE9.yml"), ~S("d\xE9p/site.yaml")]
    reason = "the file name is not valid UTF-8"
    assert recorded.parse_diagnostics == Map.new(names, &{&1, "skipped: #{reason}"})
    for name <- names, do: assert(recorded.last_sync_summary =~ "#{name}: #{reason}")
  end

  # The clone on disk as it is, with the paths git really lists in its index.
  defp index_on_disk("git", args, opts) do
    if "ls-files" in args,
      do: System.cmd("git", args, opts),
      else: on_disk_git("git", args, opts)
  end

  defp git_calls(calls) do
    receive do
      {:git_call, command, flag} -> git_calls([{command, flag} | calls])
    after
      0 -> Enum.reverse(calls)
    end
  end
end
