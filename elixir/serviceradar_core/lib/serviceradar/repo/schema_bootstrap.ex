defmodule ServiceRadar.Repo.SchemaBootstrap do
  @moduledoc """
  Decides how to bring a database up to date, and applies the schema baseline.

  A proven-empty database is created from `priv/repo/baseline/platform_schema.sql` and the
  migrations that baseline contains are recorded as applied, rather than replayed. A database
  with coherent migration history runs only what is pending. A database holding platform objects
  with no migration history is refused.

  This module exists so that decision has exactly one implementation. It previously lived inside
  `ServiceRadar.Cluster.StartupMigrations` and was therefore reachable only from service
  startup, so the paths developers and CI actually run -- `mix ecto.migrate` and the Bazel
  fixture template target -- replayed the whole migration history instead. Every entry point now
  calls the functions here.

  The repository is an argument rather than a compile-time constant: nothing in bootstrap
  classification is specific to cluster startup, and taking the repo makes the module testable
  and reusable from Mix tasks.
  """

  alias ServiceRadar.Postgres.SchemaSql

  require Logger

  @baseline_dir "priv/repo/baseline"
  @baseline_metadata_file "metadata.json"
  @default_search_path "platform, public"
  @baseline_section_headers %{
    timescaledb_policies: "-- ServiceRadar: restore TimescaleDB compression and retention.",
    seed_data: "-- ServiceRadar: seed data left by the migrations."
  }

  @type state :: :empty | :migrated | {:ambiguous, map()}

  @doc """
  Classify a database as `:empty`, `:migrated`, or `{:ambiguous, details}`.
  """
  @spec classify(module()) :: state()
  def classify(repo) do
    classify_state(migration_ledger_versions(repo), platform_owned_object_count(repo))
  end

  @doc """
  The pure classification, so both directions are testable without a database.

  Migration history wins over object count: a database that has recorded any migration is an
  upgrade, however few platform objects it happens to hold. Only a database with no history AND
  no platform objects is a fresh install. History-less platform objects are refused rather than
  guessed at, because baselining over them would overwrite a real schema.
  """
  @spec classify_state([integer()], non_neg_integer()) :: state()
  def classify_state(migration_versions, platform_object_count)
      when is_list(migration_versions) and is_integer(platform_object_count) do
    versions = migration_versions |> Enum.uniq() |> Enum.sort()

    cond do
      versions != [] ->
        :migrated

      platform_object_count == 0 ->
        :empty

      true ->
        {:ambiguous,
         %{platform_object_count: platform_object_count, migration_versions: versions}}
    end
  end

  @doc """
  Apply the committed schema baseline and record the migrations it contains as applied.

  Only call this for a database `classify/1` returned `:empty` for.
  """
  @spec apply_baseline!(module(), Path.t()) :: :ok
  def apply_baseline!(repo, migrations_path) do
    metadata = baseline_metadata!()
    schema_file = baseline_schema_file!(metadata)
    verify_baseline_checksum!(schema_file, metadata)

    versions = baseline_versions!(migrations_path, metadata)
    run_schema_file!(repo, schema_file)
    mark_baseline_migrations_applied!(repo, versions)
    record_schema_baseline!(repo, metadata)
    :ok
  end

  @doc """
  The migration ledger table Ecto's migrator actually reads and writes.

  Ecto names its ledger from the repo's `:migration_source` (defaulting to
  `"schema_migrations"`) and resolves it in the `platform` schema here, so the baseline must
  record the migrations it contains under exactly that name. Recording them anywhere else --
  notably a hardcoded `platform.schema_migrations` -- leaves Ecto blind to them and the next
  `Ecto.Migrator.run/3` replays the whole baseline from scratch (issue #321).
  """
  @spec migration_ledger_table(module()) :: String.t()
  def migration_ledger_table(repo) do
    source = repo.config()[:migration_source] || "schema_migrations"
    "platform.#{source}"
  end

  @doc """
  Make `platform.schema_migrations` and `platform.ash_schema_migrations` record the same
  versions: each receives every version the other has and it lacks.

  One schema has two ledgers because the ledger `Ecto.Migrator` reads and writes is the repo's
  `:migration_source`, and the two applications sharing `ServiceRadar.Repo` configure it
  differently. Core leaves it unset, so its migrator uses `platform.schema_migrations`. web-ng
  sets `migration_source: "ash_schema_migrations"`, so its `RequireMigrations` gate -- and any
  migrator that runs under web-ng's config, `mix serviceradar.db.migrate` and `mix ecto.migrate`
  included -- uses `platform.ash_schema_migrations`. Whichever ledger a run wrote, the other
  falls behind: web-ng then answers every route with 503, or core treats migrations that were
  applied as pending and runs them a second time.

  Ecto gives no way to make one migrator write both, so the paths this project owns converge
  the ledgers instead, and do it on BOTH sides of the migrator:

    * before it, so it computes what is pending from every version recorded in either ledger
      -- the same union `classify/1` already uses to decide that a database has history;
    * after it, so what it just applied, and any version startup's self-repair marked, reaches
      the ledger it did not write.

  `ServiceRadar.Cluster.StartupMigrations`, `mix serviceradar.db.migrate` and the fixture
  lifecycle's migrate step all call it in both places (startup's before-call sits on its
  existing-history path, since a database it has just baselined has one ledger). A version is
  only ever added, never removed, which is safe because migrations here are append-only and
  nothing rolls one back.

  Nothing is created on a database with neither ledger, where there is nothing to copy and the
  schema a ledger lives in may not exist yet; the migrator creates its own ledger on its first
  run. Otherwise a missing ledger is created before it is filled. Only missing versions are
  inserted, so running it repeatedly is a no-op.

  Returns how many versions it added to each ledger.
  """
  @spec sync_migration_ledgers!(module()) :: %{
          schema_migrations: non_neg_integer(),
          ash_schema_migrations: non_neg_integer()
        }
  def sync_migration_ledgers!(repo) do
    core = "platform.schema_migrations"
    ash = "platform.ash_schema_migrations"
    ledgers = [core, ash]

    case Enum.filter(ledgers, &table_exists?(repo, &1)) do
      [] ->
        %{schema_migrations: 0, ash_schema_migrations: 0}

      existing ->
        Enum.each(ledgers -- existing, &create_migration_ledger!(repo, &1))

        # Two copies reach the union: core first takes what only ash has, and ash then takes
        # everything core has, which by now includes its own versions.
        %{
          schema_migrations: copy_missing_versions!(repo, ash, core),
          ash_schema_migrations: copy_missing_versions!(repo, core, ash)
        }
    end
  end

  @doc """
  Versions recorded in any of the ledgers this deployment may have used.

  Three locations are read because a database can legitimately hold more than one: the ledger's
  schema follows `search_path`, and its name follows the repo's `:migration_source`. Writers
  must use `migration_ledger_table/1`; this union exists only so classification recognises
  history however it was recorded.
  """
  @spec migration_ledger_versions(module()) :: [integer()]
  def migration_ledger_versions(repo) do
    ["platform.schema_migrations", "platform.ash_schema_migrations", "public.schema_migrations"]
    |> Enum.flat_map(&migration_versions_from_table(repo, &1))
    |> Enum.uniq()
    |> Enum.sort()
  end

  @doc """
  Count of platform objects this application owns, excluding bookkeeping and extension-owned
  relations.
  """
  @spec platform_owned_object_count(module()) :: non_neg_integer()
  def platform_owned_object_count(repo) do
    if schema_exists?(repo, "platform") do
      %{rows: [[count]]} =
        repo.query!("""
        SELECT count(*)
        FROM pg_class c
        JOIN pg_namespace n ON n.oid = c.relnamespace
        LEFT JOIN pg_depend d
          ON d.classid = 'pg_class'::regclass
         AND d.objid = c.oid
         AND d.deptype = 'e'
        WHERE n.nspname = 'platform'
        AND c.relkind IN ('r', 'p', 'S', 'v', 'm', 'f')
        AND c.relname NOT IN (
          'schema_migrations',
          'ash_schema_migrations',
          'serviceradar_schema_baselines'
        )
        AND d.objid IS NULL
        """)

      count
    else
      0
    end
  end

  @doc """
  The migration version a migration filename encodes.
  """
  @spec migration_version_from_file(Path.t()) :: integer()
  def migration_version_from_file(path) do
    path
    |> Path.basename()
    |> String.split("_", parts: 2)
    |> hd()
    |> String.to_integer()
  end

  @doc """
  The statements of one generated section of the committed baseline, in file order.

  `//build/schema_baseline:generate` writes the state a schema-only dump cannot carry as
  sections headed by these comments, in this order: `:timescaledb_policies` (compression
  settings, compression and retention policies), then `:seed_data` (the rows covered migrations
  seed). A section runs to the next section's header or the end of the file. A baseline without
  the section returns `[]`.
  """
  @spec baseline_section_statements!(:timescaledb_policies | :seed_data) :: [String.t()]
  def baseline_section_statements!(section) do
    header = Map.fetch!(@baseline_section_headers, section)
    following = @baseline_section_headers |> Map.values() |> List.delete(header)

    metadata = baseline_metadata!()
    body = metadata |> baseline_schema_file!() |> File.read!()

    case String.split(body, header, parts: 2) do
      [_before, rest] ->
        rest
        |> String.split(following, parts: 2)
        |> hd()
        |> SchemaSql.split()

      [_no_section] ->
        []
    end
  end

  @doc """
  The baseline's metadata, as committed alongside the schema file.
  """
  @spec baseline_metadata!() :: map()
  def baseline_metadata! do
    path = baseline_path(@baseline_metadata_file)

    with {:ok, body} <- File.read(path),
         {:ok, metadata} <- Jason.decode(body) do
      metadata
    else
      {:error, reason} ->
        raise RuntimeError, "failed to read schema baseline metadata #{path}: #{inspect(reason)}"
    end
  end

  # -- internals ------------------------------------------------------------------------------

  defp create_migration_ledger!(repo, table) do
    repo.query!("""
    CREATE TABLE IF NOT EXISTS #{table} (
      version bigint NOT NULL PRIMARY KEY,
      inserted_at timestamp(0) without time zone
    )
    """)
  end

  defp copy_missing_versions!(repo, from, to) do
    %{num_rows: added} =
      repo.query!("""
      INSERT INTO #{to} (version, inserted_at)
      SELECT version, inserted_at FROM #{from}
      ON CONFLICT (version) DO NOTHING
      """)

    added
  end

  defp migration_versions_from_table(repo, table) do
    if table_exists?(repo, table) do
      %{rows: rows} = repo.query!("SELECT version FROM #{table}")
      Enum.map(rows, fn [version] -> version end)
    else
      []
    end
  end

  defp table_exists?(repo, qualified_table) do
    case repo.query!("SELECT to_regclass($1)", [qualified_table]) do
      %{rows: [[nil]]} -> false
      %{rows: [[_]]} -> true
    end
  end

  defp schema_exists?(repo, schema_name) do
    case repo.query!("SELECT 1 FROM pg_namespace WHERE nspname = $1", [schema_name]) do
      %{rows: []} -> false
      _ -> true
    end
  end

  defp baseline_schema_file!(%{"schema_file" => schema_file}) do
    path = baseline_path(schema_file)

    if File.regular?(path) do
      path
    else
      raise RuntimeError, "schema baseline file not found: #{path}"
    end
  end

  defp baseline_schema_file!(_metadata) do
    raise RuntimeError, "schema baseline metadata missing schema_file"
  end

  defp verify_baseline_checksum!(schema_file, %{"schema_sha256" => expected}) do
    actual =
      schema_file
      |> File.stream!(2048, [])
      |> Enum.reduce(:crypto.hash_init(:sha256), &:crypto.hash_update(&2, &1))
      |> :crypto.hash_final()
      |> Base.encode16(case: :lower)

    if actual != expected do
      raise RuntimeError,
            "schema baseline checksum mismatch for #{schema_file}: expected #{expected}, got #{actual}"
    end
  end

  defp verify_baseline_checksum!(_schema_file, _metadata) do
    raise RuntimeError, "schema baseline metadata missing schema_sha256"
  end

  defp baseline_path(file) do
    Application.app_dir(:serviceradar_core, Path.join(@baseline_dir, file))
  end

  defp run_schema_file!(repo, schema_file) do
    statements =
      SchemaSql.load_statements(schema_file,
        normalize_timescaledb_schema?: true,
        timescaledb_search_path: search_path(),
        # The baseline is a superuser's dump; the role applying it here is the ordinary
        # application role, which does not own the extensions underneath the schema. See
        # SchemaSql for what that reshapes and why the migrations already worked this way.
        apply_extension_privilege_discipline?: true
      )

    Logger.info(
      "[SchemaBootstrap] Applying schema baseline from #{schema_file} (#{length(statements)} statements)"
    )

    # The baseline carries the rows the covered migrations seed (its seed-data section), so
    # loading it is the whole bootstrap: no application-side seed list to keep in step with it.
    repo.transaction(
      fn ->
        Enum.each(statements, fn statement ->
          repo.query!(statement, [], timeout: :infinity)
        end)
      end,
      timeout: :infinity
    )
  end

  @doc """
  Returns the exact replayed versions before applying any DDL. A timestamp
  below the snapshot high-water mark may have landed on a later branch.
  """
  @spec baseline_versions!(Path.t(), map()) :: [integer()]
  def baseline_versions!(path, %{
        "migration_versions" => [_ | _] = versions,
        "included_through" => last
      }) do
    available =
      path
      |> Path.join("*.exs")
      |> Path.wildcard()
      |> MapSet.new(&migration_version_from_file/1)

    if !(versions == Enum.sort(Enum.uniq(versions)) and List.last(versions) == last and
           Enum.all?(versions, &MapSet.member?(available, &1))) do
      raise "invalid schema baseline migration versions"
    end

    versions
  end

  def baseline_versions!(_path, _metadata) do
    raise "schema baseline metadata missing migration versions"
  end

  defp mark_baseline_migrations_applied!(repo, versions) do
    ledger = migration_ledger_table(repo)

    repo.query!("""
    CREATE TABLE IF NOT EXISTS #{ledger} (
      version bigint NOT NULL PRIMARY KEY,
      inserted_at timestamp(0) without time zone
    )
    """)

    Enum.each(versions, &mark_platform_migration_applied!(repo, ledger, &1))
  end

  defp mark_platform_migration_applied!(repo, ledger, version) when is_integer(version) do
    repo.query!(
      """
      INSERT INTO #{ledger} (version, inserted_at)
      VALUES ($1, NOW())
      ON CONFLICT (version) DO NOTHING
      """,
      [version]
    )
  end

  defp record_schema_baseline!(repo, metadata) do
    repo.query!("""
      CREATE TABLE IF NOT EXISTS platform.serviceradar_schema_baselines (
      version integer NOT NULL PRIMARY KEY,
      included_through bigint NOT NULL,
      schema_sha256 text NOT NULL,
      applied_at timestamp(0) without time zone NOT NULL DEFAULT NOW()
    )
    """)

    repo.query!(
      """
      INSERT INTO platform.serviceradar_schema_baselines (version, included_through, schema_sha256)
      VALUES ($1, $2, $3)
      ON CONFLICT (version) DO UPDATE
      SET included_through = EXCLUDED.included_through,
          schema_sha256 = EXCLUDED.schema_sha256
      """,
      [metadata["version"], metadata["included_through"], metadata["schema_sha256"]]
    )
  end

  defp search_path do
    System.get_env("CNPG_SEARCH_PATH", @default_search_path)
  end
end
