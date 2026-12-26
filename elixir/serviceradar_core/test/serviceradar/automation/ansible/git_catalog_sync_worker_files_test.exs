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

  test "git checks links out as plain files on the first and later syncs", %{
    tmp_dir: tmp,
    base: base,
    repo_dir: repo_dir,
    outside: outside
  } do
    source = new_source!(tmp)
    File.ln_s!(Path.join(outside, "outside.yml"), Path.join(source, "first.yml"))
    commit!(source)

    {rows, _sync} = sync(base, git_runner: git_from(source))

    assert {:ok, %File.Stat{type: :regular}} = File.lstat(Path.join(repo_dir, "first.yml"))
    assert %{name: "Site play", parse_status: :ok} = rows["site.yml"]
    assert %{name: "first", parse_status: :error} = rows["first.yml"]

    File.ln_s!(Path.join(outside, "outside.yml"), Path.join(source, "second.yml"))
    commit!(source)

    {rows, _sync} = sync(base, git_runner: git_from(source))

    assert {:ok, %File.Stat{type: :regular}} = File.lstat(Path.join(repo_dir, "second.yml"))
    assert %{name: "second", parse_status: :error} = rows["second.yml"]
  end

  test "git reaches a repository only over HTTPS", %{
    tmp_dir: tmp,
    base: base,
    repo_dir: repo_dir
  } do
    source = new_source!(tmp)
    commit!(source)

    # The clone's own configuration sends the HTTPS address to another protocol.
    File.mkdir_p!(repo_dir)
    git!(repo_dir, ["init", "--quiet"])
    git!(repo_dir, ["remote", "add", "origin", @git_url])
    git!(repo_dir, ["config", "url.file://#{source}.insteadOf", @git_url])

    assert {:error, {:git_failed, _code, output}} =
             Worker.sync_repo(
               %PlaybookRepository{id: "repo-1", git_url: @git_url, git_ref: "main"},
               actor: nil,
               base_dir: base,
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

    repo = %PlaybookRepository{id: "repo-1", git_url: @git_url, git_ref: "main"}

    assert :ok =
             Worker.sync_repo(repo,
               actor: nil,
               base_dir: base,
               git_runner: opts[:git_runner] || fn "git", _args, _opts -> {"", 0} end,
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
