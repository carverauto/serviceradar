defmodule ServiceRadar.Automation.Ansible.GitCatalogSyncWorkerFilesTest do
  @moduledoc """
  Which files of a synced repository reach the playbook catalog, and how git fetches them.
  """

  use ExUnit.Case, async: true

  alias ServiceRadar.Automation.Ansible.GitCatalogSyncWorker, as: Worker
  alias ServiceRadar.Automation.Ansible.PlaybookRepository

  @moduletag :tmp_dir

  @git_url "https://git.example.com/playbooks.git"
  @site_playbook "- name: Site play\n  hosts: all\n"
  @outside_playbook "- name: Outside play\n  hosts: outside\n"
  @sha String.duplicate("0", 40)

  setup %{tmp_dir: tmp} do
    on_exit(fn -> File.rm_rf!(tmp) end)

    base = Path.join(tmp, "catalog")
    repo_dir = Path.join(base, "repo-1")
    outside = Path.join(tmp, "outside")
    File.mkdir_p!(base)
    File.mkdir_p!(outside)
    File.write!(Path.join(outside, "outside.yml"), @outside_playbook)

    {:ok, base: base, repo_dir: repo_dir, outside: outside}
  end

  describe "a clone already on disk" do
    setup %{repo_dir: repo_dir} do
      File.mkdir_p!(Path.join(repo_dir, ".git"))
      File.write!(Path.join(repo_dir, "site.yml"), @site_playbook)
      :ok
    end

    test "links are never followed and a linked playbook is reported as skipped", %{
      base: base,
      repo_dir: repo_dir,
      outside: outside
    } do
      File.ln_s!(Path.join(outside, "outside.yml"), Path.join(repo_dir, "linked.yml"))
      File.ln_s!(outside, Path.join(repo_dir, "linked_dir"))
      File.ln_s!(repo_dir, Path.join(repo_dir, "loop"))

      {rows, sync} = sync(base)

      assert Map.keys(rows) == ["linked.yml", "site.yml"]
      assert %{name: "Site play", parse_status: :ok} = rows["site.yml"]
      assert %{name: "linked", hosts_pattern: nil, parse_status: :error} = rows["linked.yml"]

      assert %{"linked.yml" => "skipped: " <> reason} = sync.parse_diagnostics
      assert rows["linked.yml"].parse_diagnostics == %{"skipped" => reason}
      assert sync.last_sync_summary =~ "linked.yml: #{reason}"
    end

    test "the summary names every skipped file", %{
      base: base,
      repo_dir: repo_dir,
      outside: outside
    } do
      names = for n <- 1..7, do: "linked#{n}.yml"

      for name <- names,
          do: File.ln_s!(Path.join(outside, "outside.yml"), Path.join(repo_dir, name))

      {_rows, sync} = sync(base)

      for name <- names do
        assert %{^name => "skipped: " <> reason} = sync.parse_diagnostics
        assert sync.last_sync_summary =~ "#{name}: #{reason}"
      end
    end

    test "a configured ref the remote does not have records an error naming the field", %{
      base: base
    } do
      runner = fn "git", args, _opts ->
        if "ls-remote" in args, do: {"#{@sha}\trefs/heads/main-old\n", 0}, else: {"", 0}
      end

      assert {:error, {:invalid_git_source, :git_ref, _message}} = sync_result(base, runner)
      assert_received {:sync, %{last_sync_status: :error, last_sync_summary: summary}}
      assert summary =~ "git_ref"
      refute summary =~ "main"
      refute_received {:git, [_, _, "fetch" | _]}
      refute_received {:row, _args}
    end

    test "a failed listing of the tracked files fails the sync", %{base: base} do
      runner = fn "git", args, _opts ->
        cond do
          "ls-files" in args -> {"synthetic listing failure", 128}
          "ls-remote" in args -> {"#{@sha}\trefs/heads/main\n", 0}
          true -> {"", 0}
        end
      end

      assert {:error, {:git_failed, 128, _output}} = sync_result(base, runner)
      assert_received {:sync, %{last_sync_status: :error}}
      refute_received {:row, _args}
    end

    test "a git listing that fails with nothing on standard output names the call", %{
      base: base
    } do
      for command <- ["ls-remote", "ls-files"] do
        runner = fn "git", args, _opts ->
          cond do
            command in args -> {"", 129}
            "ls-remote" in args -> {"#{@sha}\trefs/heads/main\n", 0}
            true -> {"", 0}
          end
        end

        assert {:error, {:git_failed, 129, _reason}} = sync_result(base, runner)
        assert_received {:sync, %{last_sync_summary: summary, parse_diagnostics: diagnostics}}
        assert diagnostics["git_error"] == "git #{command} exited with status 129"
        assert summary =~ "git #{command} exited with status 129"
        drain()
      end
    end

    test "git's diagnostics never hide a tracked link", %{base: base, repo_dir: repo_dir} do
      File.write!(Path.join(repo_dir, "linked.yml"), "- name: Linked play\n")

      runner = fn "git", args, opts ->
        diagnostic = if opts[:stderr_to_stdout], do: "trace: run_command: git\n", else: ""

        cond do
          "ls-files" in args -> {diagnostic <> "120000 #{@sha} 0\tlinked.yml" <> <<0>>, 0}
          "ls-remote" in args -> {diagnostic <> "#{@sha}\trefs/heads/main\n", 0}
          true -> {"", 0}
        end
      end

      assert :ok = sync_result(base, runner)
      messages = drain()
      rows = for {:row, args} <- messages, into: %{}, do: {args.path, args}

      assert %{name: "Site play", parse_status: :ok} = rows["site.yml"]
      assert %{name: "linked", parse_status: :error} = rows["linked.yml"]

      assert %{"skipped" => "a symbolic link in the repository"} =
               rows["linked.yml"].parse_diagnostics

      assert [%{last_sync_status: :ok, parse_diagnostics: diagnostics}] =
               for({:sync, args} <- messages, do: args)

      assert diagnostics["linked.yml"] == "skipped: a symbolic link in the repository"
    end

    test "a git listing record outside its documented format fails the sync", %{base: base} do
      sha41 = String.duplicate("0", 41)
      entry = "100644 #{@sha} 0\tsite.yml" <> <<0>>
      head = "#{@sha}\trefs/heads/main\n"

      for {command, output} <- [
            {"ls-files", "site.yml" <> <<0>>},
            {"ls-remote", "main\n"},
            {"ls-files", "100644 #{sha41} 0\tsite.yml" <> <<0>>},
            {"ls-remote", "#{sha41}\trefs/heads/main\n"},
            {"ls-files", entry <> <<0>>},
            {"ls-remote", head <> "\n"},
            {"ls-files", "100644 #{@sha} 0\tsite.yml"},
            {"ls-remote", "#{@sha}\trefs/heads/main"}
          ] do
        runner = fn "git", args, _opts ->
          cond do
            command in args -> {output, 0}
            "ls-remote" in args -> {"#{@sha}\trefs/heads/main\n", 0}
            true -> {"", 0}
          end
        end

        assert {:error, {:git_output, ^command}} = sync_result(base, runner)
        assert_received {:sync, %{last_sync_status: :error, last_sync_summary: summary}}
        assert summary =~ command
        refute_received {:row, _args}
        drain()
      end
    end

    test "a listing of no entries and 64-digit object ids are accepted", %{base: base} do
      sha64 = String.duplicate("0", 64)

      runner = fn "git", args, _opts ->
        cond do
          "ls-files" in args -> {"", 0}
          "ls-remote" in args -> {"#{sha64}\trefs/heads/main\n", 0}
          true -> {"", 0}
        end
      end

      assert :ok = sync_result(base, runner)
      drain()

      linked = fn "git", args, _opts ->
        if "ls-files" in args,
          do: {"120000 #{sha64} 0\tsite.yml" <> <<0>>, 0},
          else: runner.("git", args, [])
      end

      assert :ok = sync_result(base, linked)
      assert Enum.any?(drain(), &match?({:row, %{path: "site.yml", parse_status: :error}}, &1))
    end

    test "a file name that is only whitespace is named by its path", %{
      base: base,
      repo_dir: repo_dir
    } do
      File.mkdir_p!(Path.join(repo_dir, "dir"))
      File.write!(Path.join(repo_dir, " .yml"), "- hosts: all\n")
      File.write!(Path.join(repo_dir, "dir/ .yaml"), "just a line of text\n")

      {rows, _sync} = sync(base)

      assert %{name: " .yml", parse_status: :ok} = rows[" .yml"]
      assert %{name: "dir/ .yaml", parse_status: :error} = rows["dir/ .yaml"]
    end

    test "an error row that cannot be written is reported for its path", %{
      base: base,
      repo_dir: repo_dir
    } do
      File.write!(Path.join(repo_dir, "note.yml"), "just a line of text\n")
      File.write!(Path.join(repo_dir, "large.yml"), String.duplicate("#", 1_048_577))

      refuse_error_rows = fn
        %{path: "note.yml"} ->
          {:error, %RuntimeError{message: "name is required\n  in changeset"}}

        %{path: "large.yml"} ->
          {:error, :refused}

        args ->
          {:ok, args}
      end

      assert :ok = sync_result(base, &on_disk_git/3, refuse_error_rows)
      assert_received {:sync, %{parse_diagnostics: diagnostics, last_sync_summary: summary}}

      for {path, note} <- [
            {"note.yml", "row not written: name is required in changeset"},
            {"large.yml", "row not written: the write was refused"}
          ] do
        assert String.ends_with?(diagnostics[path], note)
        refute diagnostics[path] =~ "\n"
        assert summary =~ ~r/#{Regex.escape(path)}: [^,]*#{note}/
      end

      refute summary =~ "\n"
    end

    test "a file too large to be a playbook is reported as skipped", %{
      base: base,
      repo_dir: repo_dir
    } do
      padding = String.duplicate("#", 1_048_576)
      File.write!(Path.join(repo_dir, "large.yml"), @site_playbook <> padding)

      {rows, sync} = sync(base)

      assert %{parse_status: :ok} = rows["site.yml"]
      assert %{name: "large", parse_status: :error} = rows["large.yml"]
      assert %{"large.yml" => "skipped: " <> reason} = sync.parse_diagnostics
      assert sync.last_sync_summary =~ "large.yml: #{reason}"
    end

    test "a document that is not a playbook does not stop the sync", %{
      base: base,
      repo_dir: repo_dir
    } do
      File.write!(Path.join(repo_dir, "note.yml"), "just a line of text\n")
      File.write!(Path.join(repo_dir, "names.yml"), "- first\n- second\n")
      File.write!(Path.join(repo_dir, "tagged.yml"), "- name: Tagged\n  tags: [deploy, {a: 1}]\n")

      {rows, sync} = sync(base)

      assert %{parse_status: :ok} = rows["site.yml"]
      assert %{name: "note", parse_status: :error} = rows["note.yml"]
      assert %{name: "names", parse_status: :error} = rows["names.yml"]
      assert %{name: "Tagged", tags: ["deploy"], parse_status: :ok} = rows["tagged.yml"]
      assert sync.last_sync_status == :ok
      assert Enum.sort(Map.keys(sync.parse_diagnostics)) == ["names.yml", "note.yml"]
    end

    test "a file whose aliases expand past the decode limits is reported as skipped", %{
      base: base,
      repo_dir: repo_dir
    } do
      levels =
        Enum.map_join(1..7, fn level ->
          "a#{level}: &a#{level}\n" <> String.duplicate("  - *a#{level - 1}\n", 9)
        end)

      File.write!(Path.join(repo_dir, "nested.yml"), "a0: &a0 x\n" <> levels)

      {rows, sync} = sync(base)

      assert %{parse_status: :ok} = rows["site.yml"]
      assert %{name: "nested", parse_status: :error} = rows["nested.yml"]
      assert %{"nested.yml" => "skipped: " <> reason} = sync.parse_diagnostics
      assert sync.last_sync_summary =~ "nested.yml: #{reason}"
    end
  end

  test "a ref the remote does not have is reported by field before the first clone", %{
    base: base,
    repo_dir: repo_dir
  } do
    runner = fn "git", args, _opts ->
      if "ls-remote" in args,
        do: {"#{@sha}\trefs/heads/main-old\n", 0},
        else: {"fatal: Remote branch main not found in upstream origin", 128}
    end

    assert {:error, {:invalid_git_source, :git_ref, _message}} = sync_result(base, runner)
    assert_received {:sync, %{last_sync_status: :error} = recorded}
    assert recorded.last_sync_summary =~ "git_ref"
    refute recorded.last_sync_summary =~ "main"
    refute inspect(recorded.parse_diagnostics) =~ "main"
    refute_received {:git, [_, _, "clone" | _]}
    refute File.exists?(repo_dir)
  end

  test "a path git tracks as a link is skipped on the first and later syncs", %{
    tmp_dir: tmp,
    base: base,
    repo_dir: repo_dir
  } do
    # Checked out as a plain file, the link's target text is itself a valid play.
    source = new_source!(tmp)
    File.ln_s!("- name: Site.yml", Path.join(source, "first.yml"))
    commit!(source)

    {rows, sync} = sync(base, git_runner: git_from(source))

    assert {:ok, %File.Stat{type: :regular}} = File.lstat(Path.join(repo_dir, "first.yml"))
    assert %{name: "Site play", parse_status: :ok} = rows["site.yml"]
    assert %{name: "first", parse_status: :error} = rows["first.yml"]
    assert %{"first.yml" => "skipped: " <> reason} = sync.parse_diagnostics
    assert reason =~ "symbolic link"
    assert sync.last_sync_summary =~ "first.yml: #{reason}"

    File.ln_s!("- name: Site.yml", Path.join(source, "second.yml"))
    commit!(source)

    {rows, sync} = sync(base, git_runner: git_from(source))

    assert {:ok, %File.Stat{type: :regular}} = File.lstat(Path.join(repo_dir, "second.yml"))
    assert %{name: "second", parse_status: :error} = rows["second.yml"]
    assert %{"second.yml" => "skipped: " <> ^reason} = sync.parse_diagnostics
  end

  test "a ref that reads as a refspec is fetched as the branch it names", %{
    tmp_dir: tmp,
    base: base
  } do
    source = new_source!(tmp)
    commit!(source)
    git!(source, ["checkout", "--quiet", "-b", "+main"])
    git!(source, ["rm", "--quiet", "site.yml"])
    File.write!(Path.join(source, "plus.yml"), "- name: Plus play\n  hosts: all\n")
    commit!(source)

    {rows, _sync} = sync(base, git_runner: git_from(source), git_ref: "+main")
    assert Map.keys(rows) == ["plus.yml"]

    git!(source, ["checkout", "--quiet", "main"])
    File.write!(Path.join(source, "main.yml"), "- name: Main play\n  hosts: all\n")
    commit!(source)

    {rows, _sync} = sync(base, git_runner: git_from(source), git_ref: "+main")
    assert Map.keys(rows) == ["plus.yml"]
  end

  test "git reaches a repository only over HTTPS", %{
    tmp_dir: tmp,
    base: base,
    repo_dir: repo_dir
  } do
    source = new_source!(tmp)
    commit!(source)

    # Configuration sends the HTTPS address to another protocol; the environment is the worker's.
    # Standard error is kept so the refusal can be read.
    rewrite_only = fn "git", args, opts ->
      rewrite = ["-c", "url.file://#{source}.insteadOf=#{@git_url}"]
      System.cmd("git", rewrite ++ args, Keyword.put(opts, :stderr_to_stdout, true))
    end

    assert {:error, {:git_failed, _code, output}} =
             Worker.sync_repo(
               %PlaybookRepository{id: "repo-1", git_url: @git_url, git_ref: "main"},
               actor: nil,
               base_dir: base,
               git_runner: rewrite_only,
               upsert_fn: fn args, _opts -> {:ok, args} end,
               record_sync_fn: fn _repo, args, _opts -> {:ok, args} end
             )

    assert output =~ "'file' not allowed"
    refute File.exists?(Path.join(repo_dir, "site.yml"))
  end

  # Runs git as the worker asks, with the repository's HTTPS address answered by `source`.
  defp git_from(source) do
    fn "git", args, opts ->
      allow_file = &List.keystore(&1, "GIT_ALLOW_PROTOCOL", 0, {"GIT_ALLOW_PROTOCOL", "file"})
      rewrite = ["-c", "url.file://#{source}.insteadOf=#{@git_url}"]

      System.cmd("git", rewrite ++ args, Keyword.update!(opts, :env, allow_file))
    end
  end

  # Syncs repo-1 and returns the upserted rows by path and the recorded outcome. Without a
  # `:git_runner` the clone on disk is used as it is.
  defp sync(base, opts \\ []) do
    test_pid = self()
    ref = make_ref()

    repo = %PlaybookRepository{
      id: "repo-1",
      git_url: @git_url,
      git_ref: Keyword.get(opts, :git_ref, "main")
    }

    assert :ok =
             Worker.sync_repo(repo,
               actor: nil,
               base_dir: base,
               git_runner: opts[:git_runner] || (&on_disk_git/3),
               upsert_fn: fn args, _opts ->
                 send(test_pid, {ref, :row, args})
                 {:ok, args}
               end,
               record_sync_fn: fn _repo, args, _opts ->
                 send(test_pid, {ref, :sync, args})
                 {:ok, args}
               end
             )

    assert_received {^ref, :sync, sync}
    {received_rows(ref, %{}), sync}
  end

  # Answers git for the clone already on disk: branch main exists and nothing is a link.
  defp on_disk_git("git", args, _opts) do
    if "ls-remote" in args, do: {"#{@sha}\trefs/heads/main\n", 0}, else: {"", 0}
  end

  # Syncs repo-1 with `runner` and returns the result, forwarding each git call, row
  # and recorded outcome to the test process.
  defp sync_result(base, runner, upsert \\ &{:ok, &1}) do
    test_pid = self()

    Worker.sync_repo(%PlaybookRepository{id: "repo-1", git_url: @git_url, git_ref: "main"},
      actor: nil,
      base_dir: base,
      git_runner: fn "git", args, opts ->
        send(test_pid, {:git, args})
        runner.("git", args, opts)
      end,
      upsert_fn: fn args, _opts ->
        send(test_pid, {:row, args})
        upsert.(args)
      end,
      record_sync_fn: fn _repo, args, _opts ->
        send(test_pid, {:sync, args})
        {:ok, args}
      end
    )
  end

  defp drain(acc \\ []) do
    receive do
      message -> drain([message | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp received_rows(ref, rows) do
    receive do
      {^ref, :row, args} -> received_rows(ref, Map.put(rows, args.path, args))
    after
      0 -> rows
    end
  end

  # A repository on branch main with one playbook that is not committed yet.
  defp new_source!(tmp) do
    source = Path.join(tmp, "source")
    File.mkdir_p!(source)
    git!(source, ["init", "--quiet"])
    git!(source, ["checkout", "--quiet", "-b", "main"])
    File.write!(Path.join(source, "site.yml"), @site_playbook)
    source
  end

  defp commit!(dir) do
    git!(dir, ["add", "--all"])
    git!(dir, ["commit", "--quiet", "--message", "Update playbooks"])
  end

  defp git!(dir, args) do
    git = System.find_executable("git") || flunk("git is not on PATH")

    config = [
      "-c",
      "user.name=Example",
      "-c",
      "user.email=dev@example.com",
      "-c",
      "commit.gpgsign=false"
    ]

    assert {_output, 0} = System.cmd(git, config ++ args, cd: dir, stderr_to_stdout: true)
  end
end
