defmodule ServiceRadar.Automation.Ansible.GitCatalogSyncWorker do
  @moduledoc """
  Per-repository git catalog sync.

  For each registered `PlaybookRepository`, clones (or fetches and
  resets to the configured ref) the repo into a local cache directory
  and walks the working tree for `.yml` / `.yaml` files. Each file is
  parsed as an Ansible playbook (a list of plays); the first play's
  metadata becomes the catalog `Playbook` row, upserted via
  `Playbook.upsert_git` with `source_type: :git`.

  Only regular files inside the clone are read. The walk determines the sync
  count. The Git index also identifies links and tracked files the walk missed.
  Only tracked links require looking up stored rows, since a link can replace
  a previously imported file or a directory of playbooks. See the repository
  registration section of `docs/docs/ansible.md` for skip and error handling.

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
  alias ServiceRadar.Automation.Ansible.GitCatalogClone
  alias ServiceRadar.Automation.Ansible.Playbook
  alias ServiceRadar.Automation.Ansible.PlaybookRepository
  alias ServiceRadar.Jobs.SelfScheduling
  alias ServiceRadar.SweepJobs.ObanSupport
  alias ServiceRadar.YAMLDocument

  require Logger

  @default_interval_seconds 600
  @min_interval_seconds 60
  @max_playbook_bytes 1_048_576
  @link_reason "a symbolic link in the repository"
  @row_not_written "; row not written: "

  # An ordinary block-style file of @max_playbook_bytes stays well inside each of these.
  # On a busy node a long one-line flow-style file can reach :timeout_ms at a tenth of it.
  # Without aliases a decoded file cannot reach :max_decoded_bytes.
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
    * `:git_runner` — function `(command, args, opts) -> {output, exit_code}`
      mirroring `System.cmd/3`. Used by tests.
    * `:list_fn` — function `(repository_id, opts) -> {:ok, rows} | {:error, _}`
      mirroring `Playbook.list_paths_by_repository/2`. Used by tests.
    * `:upsert_fn` — function `(args, opts) -> {:ok, _} | {:error, _}`
      mirroring `Playbook.upsert_git/2`. Used by tests.
  """
  @spec sync_repo(PlaybookRepository.t(), keyword()) :: :ok | {:error, term()}
  def sync_repo(%PlaybookRepository{} = repo, opts) do
    git_runner = Keyword.get(opts, :git_runner, &System.cmd/3)

    with {:ok, base_dir} <- base_dir(opts),
         repo_dir = Path.join(base_dir, repo.id),
         :ok <- GitCatalogClone.update(repo, repo_dir, git_runner),
         {:ok, tracked} <- GitCatalogClone.tracked_paths(repo_dir, git_runner),
         relpaths = discover_yaml_files(repo_dir),
         walked = MapSet.new(relpaths),
         unread = unread_paths(tracked, walked),
         links = for({:link, path} <- tracked, do: path),
         {:ok, stored} <- stored_under_links(links, walked, repo, opts) do
      reasons = Map.merge(unread, stored)
      ingested = ingest_playbooks(repo, repo_dir, relpaths ++ Map.keys(stored), reasons, opts)

      diagnostics =
        unread
        |> Map.new(fn {path, reason} -> {printable_path(path), "skipped: " <> reason} end)
        |> Map.merge(ingested)

      record_sync(repo, :ok, sync_summary(relpaths, diagnostics), diagnostics, opts)
    else
      {:error, reason} ->
        sanitized = failure_text(reason)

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

  # Why each path git tracks is not read: every link, and each playbook file the walk
  # did not return, because its name is not valid UTF-8 or the walk could not reach it.
  defp unread_paths(tracked, walked) do
    for {type, path} <- tracked, reason = unread_reason(type, path, walked), into: %{} do
      {path, reason}
    end
  end

  defp unread_reason(:link, _path, _walked), do: @link_reason

  defp unread_reason(:file, path, walked) do
    cond do
      MapSet.member?(walked, path) or not playbook_path?(path) -> nil
      not String.valid?(path) -> "the file name is not valid UTF-8"
      true -> "the file could not be read"
    end
  end

  # Stored rows the walk did not return at a tracked link's path, or below one (imported
  # when a link to a directory was still followed). Read only when git tracks a link.
  defp stored_under_links([], _walked, _repo, _opts), do: {:ok, %{}}

  defp stored_under_links(links, walked, repo, opts) do
    list_fn = Keyword.get(opts, :list_fn, &Playbook.list_paths_by_repository/2)
    links = MapSet.new(links)

    case list_fn.(repo.id, actor: Keyword.fetch!(opts, :actor)) do
      {:ok, rows} ->
        stored =
          for %{path: path} <- rows,
              not MapSet.member?(walked, path),
              at_or_below_link?(path, links),
              into: %{},
              do: {path, @link_reason}

        {:ok, stored}

      {:error, reason} ->
        {:error, {:stored_playbooks, short_reason(reason)}}
    end
  end

  # Whether the path itself or one of its parent directories is a link.
  defp at_or_below_link?(path, links) do
    parents = for {at, 1} <- :binary.matches(path, "/"), do: binary_part(path, 0, at)
    Enum.any?([path | parents], &MapSet.member?(links, &1))
  end

  # The walk's own rule: a YAML file with no hidden component in its path.
  defp playbook_path?(path), do: yaml_file?(path) and not String.contains?("/" <> path, "/.")

  # Diagnostics are stored as text, so other bytes are written as \xHH in a quoted name.
  defp printable_path(path) do
    if String.valid?(path),
      do: path,
      else: inspect(path, binaries: :as_strings, printable_limit: :infinity)
  end

  # Reads and upserts one file at a time; only the paths are held for the whole walk.
  defp ingest_playbooks(repo, repo_dir, relpaths, reasons, opts) do
    upsert_fn = Keyword.get(opts, :upsert_fn, &Playbook.upsert_git/2)
    actor = Keyword.fetch!(opts, :actor)

    Enum.reduce(relpaths, %{}, fn relpath, diags ->
      abs = Path.join(repo_dir, relpath)
      basename = fallback_name(relpath)

      case load_playbook(abs, basename, Map.get(reasons, relpath)) do
        {:ok, parsed} ->
          args = parsed |> Map.put(:path, relpath) |> Map.put(:repository_id, repo.id)

          case upsert_fn.(args, actor: actor) do
            {:ok, _} ->
              diags

            {:error, reason} ->
              Map.put(diags, relpath, "upsert failed: #{short_reason(reason)}")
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

  # The class's own message repeats the stack trace of every error in it.
  defp short_reason(%Ash.Error.Invalid{errors: [_ | _] = errors}),
    do: Enum.map_join(errors, "; ", &short_reason/1)

  defp short_reason(%UnknownError{error: text}) when is_binary(text) do
    text |> String.trim() |> String.split("\n", parts: 2) |> hd() |> String.trim()
  end

  defp short_reason(%UnknownError{error: error}), do: short_reason(error)

  defp short_reason(reason) when is_exception(reason) do
    reason
    |> Map.replace(:bread_crumbs, [])
    |> Exception.message()
    |> String.split()
    |> Enum.join(" ")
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

  defp load_playbook(path, fallback_name, nil = _unread_reason) do
    with {:ok, body} <- read_playbook(path), do: parse_playbook(body, fallback_name)
  end

  defp load_playbook(_path, _fallback_name, reason), do: {:skip, reason}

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

  # The repositories page shows only this line, so it names every skipped path and every
  # file whose outcome has no row in the catalog.
  defp sync_summary(relpaths, diagnostics) do
    synced = Enum.count(relpaths, &(not is_map_key(diagnostics, &1)))
    skipped = for {path, "skipped: " <> reason} <- diagnostics, do: "#{path}: #{reason}"

    unrecorded =
      for {path, message} <- diagnostics,
          not_recorded?(message),
          do: "#{path}: #{message}"

    parts = labelled("skipped", skipped) ++ labelled("not recorded", unrecorded)
    Enum.join(["synced #{synced} of #{length(relpaths)} playbooks" | parts], "; ")
  end

  defp not_recorded?("skipped: " <> _reason), do: false
  defp not_recorded?("upsert failed: " <> _reason), do: true
  defp not_recorded?("read failed: " <> _reason), do: true
  defp not_recorded?("yaml parse error: " <> message), do: message =~ @row_not_written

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

  defp failure_text({:stored_playbooks, reason}),
    do: "the repository's stored playbooks could not be read: #{reason}"

  defp failure_text(:no_cache_directory),
    do: "no playbook cache directory is configured and no temporary directory is writable"

  defp failure_text(reason), do: GitCatalogClone.reason_text(reason)

  defp base_dir(opts) do
    with :error <- Keyword.fetch(opts, :base_dir), do: default_base_dir()
  end

  # A configured cache works even when no temporary directory is writable.
  defp default_base_dir do
    case Application.fetch_env(:serviceradar_core, :ansible_catalog_base_dir) do
      {:ok, dir} when is_binary(dir) and dir != "" -> {:ok, dir}
      _ -> temporary_base_dir()
    end
  end

  defp temporary_base_dir do
    case System.tmp_dir() do
      nil -> {:error, :no_cache_directory}
      dir -> {:ok, Path.join(dir, "serviceradar_ansible_catalog")}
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
