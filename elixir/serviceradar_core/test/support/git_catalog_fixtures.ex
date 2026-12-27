defmodule ServiceRadar.TestSupport.GitCatalogFixtures do
  @moduledoc """
  Local Git repositories for the playbook catalog sync, and one sync of `repo-1` whose
  catalog and recorded outcome stay in the test process.
  """

  import ExUnit.Assertions

  alias ServiceRadar.Automation.Ansible.GitCatalogSyncWorker, as: Worker
  alias ServiceRadar.Automation.Ansible.PlaybookRepository

  @git_url "https://git.example.com/playbooks.git"
  @site_playbook "- name: Site play\n  hosts: all\n"
  @sha String.duplicate("0", 40)

  # Hooks, signing and rewrites configured for the invoking user or host do not apply.
  @no_outside_config %{"GIT_CONFIG_GLOBAL" => "/dev/null", "GIT_CONFIG_NOSYSTEM" => "1"}

  @doc "A repository on branch main with one playbook that is not committed yet."
  def new_source!(tmp) do
    source = Path.join(tmp, "source")
    init_repository!(source)
    source
  end

  @doc "Makes `dir` a repository on branch main that holds site.yml, not committed."
  def init_repository!(dir) do
    File.mkdir_p!(dir)
    git!(dir, ["init", "--quiet"])
    git!(dir, ["checkout", "--quiet", "-b", "main"])
    File.write!(Path.join(dir, "site.yml"), @site_playbook)
  end

  def commit!(dir) do
    git!(dir, ["add", "--all"])
    git!(dir, ["commit", "--quiet", "--message", "Update playbooks"])
  end

  @doc "Runs git in `dir` and returns its output."
  def git!(dir, args) do
    git = System.find_executable("git") || flunk("git is not on PATH")

    config = ["-c", "user.name=Example", "-c", "user.email=dev@example.com"]
    opts = [cd: dir, env: @no_outside_config, stderr_to_stdout: true]

    assert {output, 0} = System.cmd(git, config ++ args, opts)
    output
  end

  @doc """
  Runs git with the options the worker passes, without the configuration of the invoking
  user or host.
  """
  def run_git(args, opts) do
    env = opts |> Keyword.get(:env, []) |> Map.new() |> Map.merge(@no_outside_config)
    System.cmd("git", args, Keyword.put(opts, :env, env))
  end

  @doc """
  Runs git as the worker asks, with the repository's HTTPS address answered by the local
  path `source`.
  """
  def git_from(source) do
    fn "git", args, opts ->
      allow_file = &List.keystore(&1, "GIT_ALLOW_PROTOCOL", 0, {"GIT_ALLOW_PROTOCOL", "file"})
      rewrite = ["-c", "url.file://#{source}.insteadOf=#{@git_url}"]

      run_git(rewrite ++ args, Keyword.update!(opts, :env, allow_file))
    end
  end

  @doc "Answers git for a clone already on disk: branch main exists and nothing is a link."
  def on_disk_git("git", args, _opts) do
    if "ls-remote" in args, do: {"#{@sha}\trefs/heads/main\n", 0}, else: {"", 0}
  end

  @doc """
  Syncs repo-1 and returns `{result, rows, recorded}`: the rows offered to the catalog by
  path, and the recorded outcome.

  Options: `:git_runner` (default: the clone on disk as it is), `:git_url`, `:git_ref`, `:stored`
  (paths the catalog already holds), `:stored_result` (answers the read of the stored rows
  instead of `:stored`), `:upsert` (answers each row) and `:lookup_ref`.
  Reading the stored rows sends `{:stored_rows_read, lookup_ref}` to the test process.
  """
  def sync_catalog(base, opts \\ []) do
    test_pid = self()
    ref = make_ref()
    lookup_ref = Keyword.get_lazy(opts, :lookup_ref, &make_ref/0)
    upsert = Keyword.get(opts, :upsert, &{:ok, &1})
    stored = for path <- Keyword.get(opts, :stored, []), do: %{path: path}
    stored_result = Keyword.get(opts, :stored_result, {:ok, stored})

    repo = %PlaybookRepository{
      id: "repo-1",
      git_url: Keyword.get(opts, :git_url, @git_url),
      git_ref: Keyword.get(opts, :git_ref, "main")
    }

    result =
      Worker.sync_repo(repo,
        actor: nil,
        base_dir: base,
        git_runner: Keyword.get(opts, :git_runner, &on_disk_git/3),
        list_fn: fn "repo-1", _opts ->
          send(test_pid, {:stored_rows_read, lookup_ref})
          stored_result
        end,
        upsert_fn: fn args, _opts ->
          send(test_pid, {ref, :row, args})
          upsert.(args)
        end,
        record_sync_fn: fn _repo, args, _opts ->
          send(test_pid, {ref, :recorded, args})
          {:ok, args}
        end
      )

    assert_received {^ref, :recorded, recorded}
    {result, received_rows(ref, %{}), recorded}
  end

  defp received_rows(ref, rows) do
    receive do
      {^ref, :row, args} -> received_rows(ref, Map.put(rows, args.path, args))
    after
      0 -> rows
    end
  end
end
