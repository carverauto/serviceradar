defmodule ServiceRadar.Analytics.StarRocks.Schema do
  @moduledoc """
  The versioned StarRocks DDL under `priv/starrocks`, as data.

  The files are read at compile time and baked into the module, so a release
  carries its own schema and `SchemaMigrator` never depends on a priv directory
  being staged next to it. Each `NNNN_name.sql` file is one migration; its
  number is the version recorded in the warehouse ledger.

  The files pin the database name `serviceradar` and `replication_num` 3.
  `retarget/3` rewrites both for the deployment, which is what lets a single
  node Compose warehouse and a three-replica cluster share one set of files.
  """

  @dir Path.expand("../../../../priv/starrocks", __DIR__)
  @file_pattern ~r/^(\d{4})_([a-z0-9_]+)\.sql$/
  @database_pattern ~r/^[A-Za-z_][A-Za-z0-9_]*$/
  @add_column_pattern ~r/^ALTER\s+TABLE\s+(\S+)\s+ADD\s+COLUMN\s+`?([A-Za-z_][A-Za-z0-9_]*)`?\s/i
  @redistribute_pattern ~r/^ALTER\s+TABLE\s+(\S+)\s+DISTRIBUTED\s+BY\s+HASH\s*\([^)]*\)\s+(DEFAULT\s+)?BUCKETS\s+(\d+)\s*$/i
  @modify_column_pattern ~r/^ALTER\s+TABLE\s+(\S+)\s+MODIFY\s+COLUMN\s+`?([A-Za-z_][A-Za-z0-9_]*)`?\s+([A-Za-z]+(?:\(\d+\))?)/i
  @bloom_filter_pattern ~r/^ALTER\s+TABLE\s+(\S+)\s+SET\s*\(\s*"bloom_filter_columns"\s*=\s*"([^"]*)"\s*\)\s*$/i

  @paths @dir |> Path.join("*.sql") |> Path.wildcard() |> Enum.sort()

  for path <- @paths do
    @external_resource path
  end

  @sources Enum.map(@paths, &{Path.basename(&1), File.read!(&1)})

  @type migration :: %{
          required(:version) => pos_integer(),
          required(:name) => String.t(),
          required(:checksum) => String.t(),
          required(:statements) => [String.t()],
          optional(:run) => (map() -> :ok | {:error, term()})
        }

  # Versions that cannot be written as statements, run as code by the
  # migrator. Each module exposes version/0, name/0 and run/1.
  @code_steps [ServiceRadar.Analytics.StarRocks.TraceTableMigration]

  @doc "Every shipped migration, ordered by version."
  @spec migrations() :: [migration()]
  def migrations, do: build(@sources, @code_steps)

  @doc false
  @spec build([{String.t(), String.t()}], [module()]) :: [migration()]
  def build(sources, code_steps) when is_list(code_steps) do
    steps =
      Enum.map(code_steps, fn module ->
        %{
          version: module.version(),
          name: module.name(),
          checksum:
            :sha256 |> :crypto.hash("code:" <> inspect(module)) |> Base.encode16(case: :lower),
          statements: [],
          run: &module.run/1
        }
      end)

    sources
    |> build()
    |> Kernel.++(steps)
    |> Enum.sort_by(& &1.version)
    |> tap(fn migrations ->
      versions = Enum.map(migrations, & &1.version)

      if versions != Enum.uniq(versions) do
        raise ArgumentError, "StarRocks schema versions are not unique: #{inspect(versions)}"
      end
    end)
  end

  @doc false
  @spec build([{String.t(), String.t()}]) :: [migration()]
  def build(sources) when is_list(sources) do
    migrations =
      sources
      |> Enum.map(fn {filename, sql} ->
        case Regex.run(@file_pattern, filename) do
          [_, version, name] ->
            %{
              version: String.to_integer(version),
              name: name,
              checksum: :sha256 |> :crypto.hash(sql) |> Base.encode16(case: :lower),
              statements: statements(sql)
            }

          nil ->
            raise ArgumentError, "StarRocks schema file #{filename} is not named NNNN_name.sql"
        end
      end)
      |> Enum.sort_by(& &1.version)

    versions = Enum.map(migrations, & &1.version)

    if versions != Enum.uniq(versions) do
      raise ArgumentError, "StarRocks schema versions are not unique: #{inspect(versions)}"
    end

    migrations
  end

  @doc """
  Splits a schema file into statements, dropping `--` comment lines.

  The Frontend rejects a comment sent as a statement of its own, so comments
  never leave this module.
  """
  @spec statements(String.t()) :: [String.t()]
  def statements(sql) when is_binary(sql) do
    sql
    |> String.split("\n")
    |> Enum.reject(&String.starts_with?(String.trim_leading(&1), "--"))
    |> Enum.join("\n")
    |> String.split(~r/;[ \t]*(\n|\z)/)
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
  end

  @doc "Rewrites the pinned database name and replication factor for this deployment."
  @spec retarget(String.t(), String.t(), pos_integer()) :: String.t()
  def retarget(statement, database, replication_num)
      when is_binary(statement) and is_binary(database) and is_integer(replication_num) and
             replication_num > 0 do
    if !valid_database?(database) do
      raise ArgumentError, "invalid StarRocks database name: #{inspect(database)}"
    end

    statement
    |> String.replace(~r/\bserviceradar(?=\.)/, database)
    |> String.replace(
      ~r/(CREATE\s+DATABASE\s+IF\s+NOT\s+EXISTS\s+)serviceradar\b/i,
      "\\1#{database}"
    )
    |> String.replace(~s("replication_num" = "3"), ~s("replication_num" = "#{replication_num}"))
  end

  @doc """
  Whether a migration can only run over partitioned telemetry tables.

  StarRocks refuses a materialized view `PARTITION BY` a column that does not
  come from a partitioned base table, so such a migration has to wait for a
  warehouse created before partitioning to be rebuilt.
  """
  @spec needs_partitioned_tables?(migration()) :: boolean()
  # A code step rebuilds partitioned tables and their rollups itself, so it
  # runs after the partition rebuild like the migrations that create them.
  def needs_partitioned_tables?(%{run: run}) when is_function(run, 1), do: true

  def needs_partitioned_tables?(%{statements: statements}) do
    Enum.any?(
      statements,
      &Regex.match?(~r/^CREATE\s+MATERIALIZED\s+VIEW\b[^;]*?\bPARTITION\s+BY\b/is, &1)
    )
  end

  @spec valid_database?(term()) :: boolean()
  def valid_database?(database),
    do: is_binary(database) and Regex.match?(@database_pattern, database)

  @doc """
  Recognises `ALTER TABLE t ADD COLUMN c ...`.

  StarRocks has no `ADD COLUMN IF NOT EXISTS`, and the CREATE in 0001 already
  carries every later column, so the migrator has to ask before it adds.
  """
  @spec add_column(String.t()) :: {:ok, {String.t(), String.t()}} | :error
  def add_column(statement) when is_binary(statement) do
    case Regex.run(@add_column_pattern, statement) do
      [_, table, column] -> {:ok, {table |> String.split(".") |> List.last(), column}}
      nil -> :error
    end
  end

  @doc """
  Recognises `ALTER TABLE t MODIFY COLUMN c TYPE ...` and returns the target
  type, lower-cased as `information_schema.columns.COLUMN_TYPE` reports it.

  StarRocks refuses a MODIFY that changes nothing, and a fresh install's
  CREATE already carries the modified type, so the migrator compares first.
  """
  @spec modify_column(String.t()) :: {:ok, {String.t(), String.t(), String.t()}} | :error
  def modify_column(statement) when is_binary(statement) do
    case Regex.run(@modify_column_pattern, statement) do
      [_, table, column, type] ->
        {:ok, {table |> String.split(".") |> List.last(), column, String.downcase(type)}}

      nil ->
        :error
    end
  end

  @doc """
  Recognises a bucket-count change, `ALTER TABLE t DISTRIBUTED BY HASH(...)
  [DEFAULT] BUCKETS n`.

  With DEFAULT it sets only the count new partitions are created with, at
  once. Without it, it is StarRocks' optimize job, which rewrites the existing
  partitions in the background; the migrator skips it when nothing would
  change and waits for it to finish.
  """
  @spec redistribute(String.t()) ::
          {:ok, {String.t(), pos_integer(), :default | :rewrite}} | :error
  def redistribute(statement) when is_binary(statement) do
    case Regex.run(@redistribute_pattern, statement) do
      [_, table, default, buckets] ->
        kind = if default == "", do: :rewrite, else: :default
        {:ok, {table |> String.split(".") |> List.last(), String.to_integer(buckets), kind}}

      nil ->
        :error
    end
  end

  @doc """
  Recognises `ALTER TABLE t SET ("bloom_filter_columns" = "...")`.

  StarRocks refuses a bloom-filter ALTER that changes nothing, and a fresh
  install's CREATE already carries the bloom filter, so the migrator compares
  against `SHOW CREATE TABLE` first and awaits the schema change job when it
  runs.
  """
  @spec set_bloom_filter_columns(String.t()) ::
          {:ok, {:bloom_filter_columns, String.t(), [String.t()]}} | :error
  def set_bloom_filter_columns(statement) when is_binary(statement) do
    case Regex.run(@bloom_filter_pattern, statement) do
      [_, table, columns] ->
        normalized =
          columns
          |> String.split(",")
          |> Enum.map(&String.trim/1)
          |> Enum.reject(&(&1 == ""))
          |> Enum.sort()

        {:ok, {:bloom_filter_columns, table |> String.split(".") |> List.last(), normalized}}

      nil ->
        :error
    end
  end
end
