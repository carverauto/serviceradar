defmodule ServiceRadar.Automation.Ansible.GitCatalogSyncWorker do
  @moduledoc """
  Per-repository git catalog sync.

  For each registered `PlaybookRepository`, clones (or fetches and
  resets to the configured ref) the repo into a local cache directory
  and walks the working tree for `.yml` / `.yaml` files. Each file is
  parsed as an Ansible playbook (a list of plays); the first play's
  metadata becomes the catalog `Playbook` row, upserted via
  `Playbook.upsert_git` with `source_type: :git`.

  Only regular files inside the clone are read. A path git tracks as a
  symbolic link is reported as skipped without being read, and a link
  already on disk is skipped the same way, never followed. A file over
  1 MiB, or one that does not decode within the memory, time and size
  limits, is skipped the same way.

  Path layout: `<base_dir>/<repository_id>/`. For cache configuration and
  temporary-directory requirements, see `docs/docs/ansible.md`,
  "Configure environment variables". Each pod has its own cache; sharing
  across pods isn't required since the upsert is idempotent.

  The stored address and ref are checked again before git runs. A repository
  that fails the check records a sync error and is not fetched.

  v1 limitations:
    * Only HTTPS git remotes (no SSH key configuration yet).
    * No credential support -- public repos only. Private repos via
      HTTPS deploy token via the credential broker is a planned v1
      feature but lives in a follow-up commit since it touches the
      System.cmd environment plumbing.
    * No incremental "what changed since last sync" -- every tick
      re-parses every file. Cheap for typical playbook repos
      (< 100 YAML files).

  Cadence: `repository.sync_interval_seconds` (default 600s, min 60s).
  See openspec change `add-ansible-integration` task 3.3.
  """

  use Oban.Worker,
    queue: :ansible_catalog,
    max_attempts: 1,
    unique: [period: :infinity, states: :incomplete]

  alias Ash.Error.Unknown.UnknownError
  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Automation.Ansible.Playbook
  alias ServiceRadar.Automation.Ansible.PlaybookRepository
  alias ServiceRadar.Automation.Ansible.Validations.GitSource
  alias ServiceRadar.Jobs.SelfScheduling
  alias ServiceRadar.SweepJobs.ObanSupport
  alias ServiceRadar.YAMLDocument

  require Logger

  @default_interval_seconds 600
  @min_interval_seconds 60
  @max_playbook_bytes 1_048_576
  @git_link_mode "120000"
  @row_not_written "; row not written: "
  @ls_files_record ~r/\A([0-7]{6}) [0-9a-f]{40}(?:[0-9a-f]{24})? [0-3]\t(.+)\z/s
  @ls_remote_record ~r/\A[0-9a-f]{40}(?:[0-9a-f]{24})?\t(\S+)\z/

  # GitSource accepts only HTTPS addresses, so git is held to the same protocol.
  @git_env [
    {"GIT_ALLOW_PROTOCOL", "https"},
    {"GIT_TERMINAL_PROMPT", "0"},
    {"GIT_CONFIG_NOSYSTEM", "1"}
  ]

  # An ordinary file of @max_playbook_bytes stays well inside each of these. Without
  # aliases a decoded file cannot reach :max_decoded_bytes.
  @yaml_limits [
    max_heap_words: 32_000_000,
    timeout_ms: 15_000,
    max_decoded_bytes: 4 * @max_playbook_bytes
  ]

  @spec ensure_scheduled(String.t()) ::
          {:ok, Oban.Job.t()} | {:ok, :already_scheduled} | {:error, term()}
  def ensure_scheduled(repository_id) when is_binary(repository_id) do
    if scheduled_for?(repository_id) do
      {:ok, :already_scheduled}
    else
      %{"repository_id" => repository_id}
      |> new()
      |> ObanSupport.safe_insert()
    end
  end

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"repository_id" => repository_id}}) do
    actor = SystemActor.system(:awx_git_catalog_sync_worker)

    case PlaybookRepository.get_by_id(repository_id, actor: actor) do
      {:ok, repo} ->
        result = sync_repo(repo, actor: actor)
        schedule_next(repo)

        case result do
          {:error, {:sync_not_recorded, _reason}} = error -> error
          _recorded -> :ok
        end

      {:error, _reason} ->
        :ok
    end
  end

  def perform(%Oban.Job{args: args}) do
    Logger.error("AWX GitCatalogSyncWorker: invalid args", args: inspect(args))
    {:error, :invalid_args}
  end

  @doc """
  Sync a single repository: clone or fetch+reset, walk YAML files,
  upsert per-file `Playbook` rows and record the outcome on the repository.
  A recorded source failure returns `{:error, reason}` but completes the job.
  If recording either outcome fails, `{:error, {:sync_not_recorded, reason}}`
  propagates to Oban after scheduling the next sync.

  Options:
    * `:actor` (required for Ash calls)
    * `:base_dir` — override clone location
    * `:git_runner` — function `(args, opts) -> {output, exit_code}`
      mirroring `System.cmd/3`. Used by tests.
    * `:upsert_fn` — function `(args, opts) -> {:ok, _} | {:error, _}`
      mirroring `Playbook.upsert_git/2`. Used by tests.
  """
  @spec sync_repo(PlaybookRepository.t(), keyword()) :: :ok | {:error, term()}
  def sync_repo(%PlaybookRepository{} = repo, opts) do
    base_dir = Keyword.get_lazy(opts, :base_dir, &default_base_dir/0)
    repo_dir = Path.join(base_dir, repo.id)

    with :ok <- ensure_clone(repo, repo_dir, opts),
         {:ok, links} <- tracked_links(repo_dir, opts) do
      relpaths = discover_yaml_files(repo_dir)
      diagnostics = ingest_playbooks(repo, repo_dir, relpaths, links, opts)
      record_sync(repo, :ok, sync_summary(relpaths, diagnostics), diagnostics, opts)
    else
      {:error, reason} ->
        sanitized = sanitize_git_error(reason)

        Logger.warning("AWX GitCatalogSyncWorker: git sync failed",
          repository_id: repo.id,
          reason: sanitized
        )

        recorded =
          record_sync(
            repo,
            :error,
            "git sync failed: #{sanitized}",
            %{"git_error" => sanitized},
            opts
          )

        with :ok <- recorded, do: {:error, reason}
    end
  end

  ## Pure helpers --------------------------------------------------------------

  @doc """
  Parse a playbook YAML string into a metadata map suitable for
  `Playbook.upsert_git`. Returns `{:ok, args}`, `{:error, reason}`,
  or `{:skip, reason}` when decoding reaches a limit. Empty playbooks
  parse cleanly with empty fields (we still want a row to mark the
  file as recognized). A document whose first play is not a mapping
  is a parse error.

  Extracted fields come from the first play in the playbook:
    * `name` — from `name:`, falling back to the file's basename
    * `description` — from a top-level YAML comment, when easy to
      detect; otherwise nil. (We don't try hard.)
    * `hosts_pattern` — from `hosts:`
    * `tags` — from `tags:` (top-level on the play), scalars only
    * `declared_vars` — from `vars:`
    * `vars_prompt` — from `vars_prompt:`

  Caller supplies the file basename as a fallback for `name`.
  """
  @spec parse_playbook(String.t(), String.t()) ::
          {:ok, map()} | {:skip, String.t()} | {:error, term()}
  def parse_playbook(yaml, fallback_name) when is_binary(yaml) do
    case YAMLDocument.decode(yaml, @yaml_limits) do
      {:ok, parsed} ->
        parsed |> List.wrap() |> normalize_playbook(fallback_name)

      {:error, :bounded} ->
        {:skip, "the YAML does not decode within the memory, time and size limits"}

      {:error, %YamlElixir.ParsingError{message: msg}} ->
        {:error, {:parse_error, msg}}

      {:error, reason} ->
        {:error, {:parse_error, inspect(reason)}}
    end
  end

  defp normalize_playbook([], fallback_name), do: {:ok, playbook_args(%{}, fallback_name)}

  defp normalize_playbook([first | _], fallback_name) when is_map(first),
    do: {:ok, playbook_args(first, fallback_name)}

  defp normalize_playbook(_plays, _fallback_name),
    do: {:error, {:parse_error, "the first play is not a mapping"}}

  defp playbook_args(first, fallback_name) do
    %{
      name: string_or(first["name"], fallback_name),
      description: nil,
      hosts_pattern: string_or(first["hosts"], nil),
      tags: tag_list(first["tags"]),
      declared_vars: map_or(first["vars"], %{}),
      vars_prompt: list_of_maps_or(first["vars_prompt"], []),
      parse_status: :ok,
      parse_diagnostics: %{},
      metadata: %{}
    }
  end

  defp string_or(v, fallback) when is_binary(v) do
    if String.trim(v) == "", do: fallback, else: v
  end

  defp string_or(_, fallback), do: fallback

  defp tag_list(v) when is_list(v), do: v |> Enum.filter(&tag?/1) |> Enum.map(&to_string/1)
  defp tag_list(v) when is_binary(v), do: v |> String.split(",") |> Enum.map(&String.trim/1)
  defp tag_list(_), do: []

  defp tag?(nil), do: false
  defp tag?(v), do: is_binary(v) or is_number(v) or is_atom(v)

  defp map_or(v, _) when is_map(v), do: v
  defp map_or(_, fallback), do: fallback

  defp list_of_maps_or(v, _) when is_list(v) do
    Enum.filter(v, &is_map/1)
  end

  defp list_of_maps_or(_, fallback), do: fallback

  @doc """
  List `.yml` and `.yaml` files in `dir` recursively, returning paths
  relative to `dir`. Skips dotfiles and descends only into real
  directories, not links to them.
  """
  @spec discover_yaml_files(Path.t()) :: [Path.t()]
  def discover_yaml_files(dir) do
    do_walk(dir, dir)
  end

  defp do_walk(base, current) do
    case File.ls(current) do
      {:ok, names} ->
        names
        |> Enum.reject(&String.starts_with?(&1, "."))
        |> Enum.flat_map(fn name ->
          path = Path.join(current, name)

          cond do
            real_directory?(path) -> do_walk(base, path)
            yaml_file?(name) -> [Path.relative_to(path, base)]
            true -> []
          end
        end)

      _ ->
        []
    end
  end

  defp real_directory?(path), do: match?({:ok, %File.Stat{type: :directory}}, File.lstat(path))

  defp yaml_file?(name) do
    Path.extname(name) in [".yml", ".yaml"]
  end

  ## Internals -----------------------------------------------------------------

  defp ensure_clone(%PlaybookRepository{} = repo, repo_dir, opts) do
    with :ok <- check_source(:git_url, repo.git_url),
         :ok <- check_source(:git_ref, repo.git_ref) do
      clone_or_fetch(repo, repo_dir, opts)
    end
  end

  # Rows stored before the resource checked these values can still hold others.
  defp check_source(field, value) do
    with {:error, message} <- GitSource.check(field, value),
         do: {:error, {:invalid_git_source, field, message}}
  end

  defp clone_or_fetch(%PlaybookRepository{git_url: url, git_ref: ref} = repo, repo_dir, opts) do
    git_runner = Keyword.get(opts, :git_runner, &System.cmd/3)

    if File.dir?(Path.join(repo_dir, ".git")) do
      set_url = ["remote", "set-url", "--end-of-options", "origin", url]

      with {:ok, _} <- git(git_runner, set_url, cd: repo_dir),
           {:ok, full_ref} <- resolve_ref(git_runner, ref, "origin", repo_dir),
           fetch = ["fetch", "--depth", "50", "--prune", "--end-of-options", "origin", full_ref],
           {:ok, _} <- git(git_runner, fetch, cd: repo_dir),
           {:ok, _} <- git(git_runner, ["reset", "--hard", "FETCH_HEAD"], cd: repo_dir) do
        :ok
      end
    else
      File.mkdir_p!(Path.dirname(repo_dir))

      clone = ["clone", "--depth", "50", "--branch", ref, "--", url, repo_dir]

      with {:ok, _full_ref} <- resolve_ref(git_runner, ref, url, nil),
           {:ok, _} <- git(git_runner, clone, cd: nil) do
        # Touch repo_id so future runs hit the fast path.
        _ = repo
        :ok
      end
    end
  end

  # fetch reads its argument as a refspec, so it gets the full name. Branches come
  # before tags, the order `git clone --branch` uses. A clone checks the ref the same
  # way first, so a missing ref is reported by field on every path.
  defp resolve_ref(git_runner, ref, remote, cd) do
    candidates = ["refs/heads/" <> ref, "refs/tags/" <> ref]
    ls_remote = ["ls-remote", "--end-of-options", remote | candidates]

    with {:ok, output} <- git(git_runner, ls_remote, cd: cd, data: true),
         {:ok, advertised} <- parse_records(output, "\n", @ls_remote_record, "ls-remote") do
      case Enum.find(candidates, &(&1 in advertised)) do
        nil -> {:error, {:invalid_git_source, :git_ref, "does not name a branch or tag"}}
        full_ref -> {:ok, full_ref}
      end
    end
  end

  # With core.symlinks=false a tracked link is a regular file on disk, so git
  # reports which paths are links.
  defp tracked_links(repo_dir, opts) do
    git_runner = Keyword.get(opts, :git_runner, &System.cmd/3)

    ls_files = ["ls-files", "--stage", "-z"]

    with {:ok, output} <- git(git_runner, ls_files, cd: repo_dir, data: true),
         {:ok, entries} <- parse_records(output, <<0>>, @ls_files_record, "ls-files") do
      {:ok, for([@git_link_mode, path] <- entries, into: MapSet.new(), do: path)}
    end
  end

  # Every record must have the documented shape and end with its separator; one that
  # does not fails the sync. Empty output lists nothing.
  defp parse_records("", _separator, _pattern, _command), do: {:ok, []}

  defp parse_records(output, separator, pattern, command) do
    if String.ends_with?(output, separator) do
      output |> String.split(separator) |> Enum.drop(-1) |> match_records(pattern, command)
    else
      {:error, {:git_output, command}}
    end
  end

  defp match_records(records, pattern, command) do
    Enum.reduce_while(records, {:ok, []}, fn record, {:ok, acc} ->
      case Regex.run(pattern, record, capture: :all_but_first) do
        nil -> {:halt, {:error, {:git_output, command}}}
        [single] -> {:cont, {:ok, [single | acc]}}
        captures -> {:cont, {:ok, [captures | acc]}}
      end
    end)
  end

  # Output read as data is standard output only; git's diagnostics stay out of it.
  defp git(runner, args, opts) do
    cmd_opts = [env: @git_env]
    cmd_opts = if opts[:data], do: cmd_opts, else: [{:stderr_to_stdout, true} | cmd_opts]
    cmd_opts = if opts[:cd], do: Keyword.put(cmd_opts, :cd, opts[:cd]), else: cmd_opts

    # Links in the repository are checked out as plain files holding the link text.
    case runner.("git", ["-c", "core.symlinks=false" | args], cmd_opts) do
      {output, 0} -> {:ok, output}
      {output, code} -> {:error, {:git_failed, code, failure_reason(args, code, output)}}
    end
  rescue
    err in ErlangError -> {:error, {:git_unavailable, Exception.message(err)}}
  end

  # A call whose diagnostics went to standard error still reports which call failed.
  defp failure_reason([subcommand | _], code, output) do
    case String.trim(to_string(output)) do
      "" -> "git #{subcommand} exited with status #{code}"
      reason -> reason
    end
  end

  # Reads and upserts one file at a time; only the paths are held for the whole walk.
  defp ingest_playbooks(repo, repo_dir, relpaths, links, opts) do
    upsert_fn = Keyword.get(opts, :upsert_fn, &Playbook.upsert_git/2)
    actor = Keyword.fetch!(opts, :actor)

    Enum.reduce(relpaths, %{}, fn relpath, diags ->
      abs = Path.join(repo_dir, relpath)
      basename = fallback_name(relpath)

      case load_playbook(abs, basename, relpath in links) do
        {:ok, parsed} ->
          args = parsed |> Map.put(:path, relpath) |> Map.put(:repository_id, repo.id)

          case upsert_fn.(args, actor: actor) do
            {:ok, _} ->
              diags

            {:error, reason} ->
              Map.put(diags, relpath, "upsert failed: #{inspect(reason)}")
          end

        {:error, {:parse_error, msg}} ->
          error_args = error_args(repo, relpath, basename, %{"yaml_error" => msg})
          note = error_row_note(upsert_fn.(error_args, actor: actor))
          Map.put(diags, relpath, "yaml parse error: #{msg}#{note}")

        {:skip, reason} ->
          skip_args = error_args(repo, relpath, basename, %{"skipped" => reason})
          note = error_row_note(upsert_fn.(skip_args, actor: actor))
          Map.put(diags, relpath, "skipped: #{reason}#{note}")

        {:error, reason} ->
          Map.put(diags, relpath, "read failed: #{inspect(reason)}")
      end
    end)
  end

  # The name attribute trims, so a file name that is only whitespace falls back to the path.
  defp fallback_name(relpath) do
    name = relpath |> Path.basename() |> Path.rootname()
    if String.trim(name) == "", do: relpath, else: name
  end

  defp error_row_note({:ok, _row}), do: ""
  defp error_row_note({:error, reason}), do: @row_not_written <> short_reason(reason)

  # Ash wraps database exceptions with action breadcrumbs and a rendered stack trace.
  # The first line of the underlying error carries the database message.
  defp short_reason(%Ash.Error.Unknown{errors: [error | _]}), do: short_reason(error)

  defp short_reason(%UnknownError{error: text}) when is_binary(text) do
    text |> String.trim() |> String.split("\n", parts: 2) |> hd() |> String.trim()
  end

  defp short_reason(%UnknownError{error: error}), do: short_reason(error)

  defp short_reason(reason) when is_exception(reason) do
    reason |> Exception.message() |> String.split() |> Enum.join(" ")
  end

  defp short_reason(_reason), do: "the write was refused"

  defp error_args(repo, relpath, name, diagnostics) do
    %{
      repository_id: repo.id,
      path: relpath,
      name: name,
      description: nil,
      hosts_pattern: nil,
      tags: [],
      declared_vars: %{},
      vars_prompt: [],
      parse_status: :error,
      parse_diagnostics: diagnostics,
      metadata: %{}
    }
  end

  defp load_playbook(_path, _fallback_name, true = _tracked_link?),
    do: {:skip, "a symbolic link in the repository"}

  defp load_playbook(path, fallback_name, false = _tracked_link?) do
    with {:ok, body} <- read_playbook(path), do: parse_playbook(body, fallback_name)
  end

  defp read_playbook(path) do
    case File.lstat(path) do
      {:ok, %File.Stat{type: :regular, size: size}} when size > @max_playbook_bytes ->
        {:skip, "file is larger than 1 MiB"}

      {:ok, %File.Stat{type: :regular}} ->
        File.read(path)

      {:ok, %File.Stat{type: type}} ->
        {:skip, "not a regular file (#{type})"}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # The repositories page shows only this line, so skipped files are named in it.
  defp sync_summary(relpaths, diagnostics) do
    synced = "synced #{length(relpaths) - map_size(diagnostics)} of #{length(relpaths)} playbooks"
    skipped = for {path, "skipped: " <> reason} <- diagnostics, do: "#{path}: #{reason}"

    unwritten =
      for {path, "yaml parse error: " <> _ = message} <- diagnostics,
          String.contains?(message, @row_not_written),
          do: "#{path}: #{message}"

    parts = labelled("skipped", skipped) ++ labelled("not recorded", unwritten)
    Enum.join([synced | parts], "; ")
  end

  defp labelled(_label, []), do: []
  defp labelled(label, entries), do: ["#{label} #{Enum.join(entries, ", ")}"]

  defp record_sync(repo, status, summary, diagnostics, opts) do
    actor = Keyword.fetch!(opts, :actor)
    record_fn = Keyword.get(opts, :record_sync_fn, &default_record_sync/3)

    args = %{
      last_sync_status: status,
      last_sync_summary: summary,
      parse_diagnostics: diagnostics
    }

    case record_fn.(repo, args, actor: actor) do
      {:ok, _repo} ->
        :ok

      {:error, reason} ->
        short = short_reason(reason)

        Logger.warning(
          "AWX GitCatalogSyncWorker: sync outcome not recorded for repository " <>
            "#{repo.id}: #{short}"
        )

        {:error, {:sync_not_recorded, short}}
    end
  end

  defp default_record_sync(repo, args, opts) do
    PlaybookRepository.record_sync(repo, args, opts)
  end

  defp sanitize_git_error({:git_failed, _code, output}) do
    # Strip credentials that may have ended up in error output (rare,
    # since we send public-repo-only URLs in v1, but defense-in-depth).
    output
    |> String.replace(~r/https?:\/\/[^@\s]+@/, "<credentials>@")
    |> String.slice(0, 200)
  end

  defp sanitize_git_error({:invalid_git_source, field, message}), do: "#{field} #{message}"

  defp sanitize_git_error({:git_output, command}),
    do: "git #{command} printed a record that is not in its documented format"

  defp sanitize_git_error(other), do: other |> inspect() |> String.slice(0, 200)

  defp default_base_dir do
    # Application.get_env/3 evaluates its default eagerly. Keep temporary-directory
    # lookup lazy so a configured cache works even when no writable temp dir exists.
    case Application.fetch_env(:serviceradar_core, :ansible_catalog_base_dir) do
      {:ok, dir} when is_binary(dir) and dir != "" ->
        dir

      _ ->
        Path.join(System.tmp_dir!(), "serviceradar_ansible_catalog")
    end
  end

  defp schedule_next(%PlaybookRepository{} = repo) do
    seconds = interval_seconds(repo)

    _ =
      __MODULE__
      |> SelfScheduling.successor_changeset(%{"repository_id" => repo.id}, seconds)
      |> ObanSupport.safe_insert()

    :ok
  end

  defp interval_seconds(%PlaybookRepository{sync_interval_seconds: s})
       when is_integer(s) and s > 0 do
    max(@min_interval_seconds, s)
  end

  defp interval_seconds(_), do: @default_interval_seconds

  defp scheduled_for?(repository_id) do
    import Ecto.Query

    query =
      from(job in Oban.Job,
        where:
          job.worker == ^Oban.Worker.to_string(__MODULE__) and
            fragment("? -> ?", job.args, "repository_id") == ^repository_id and
            job.state in ["available", "scheduled", "executing", "retryable"],
        limit: 1
      )

    ServiceRadar.Repo.exists?(query, prefix: ObanSupport.prefix())
  end
end
