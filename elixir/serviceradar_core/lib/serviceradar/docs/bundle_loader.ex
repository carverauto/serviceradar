defmodule ServiceRadar.Docs.BundleLoader do
  @moduledoc """
  Installs the docs bundles shipped in the core-elx image into CNPG.

  Runs once per core start, after startup migrations, in a temporary task so it never
  blocks startup. Each replica takes a transaction-scoped advisory lock for the
  source before comparing checksums. If the checksums match, it refreshes the
  version and commit and clears prior errors, preserving `loaded_at` and all chunks.
  If they differ or the source is new, the loader performs three steps atomically.

    1. upserts chunks by `(source, chunk_key)`, keeping a stored embedding only when
       the chunk's `content_hash` is unchanged;
    2. deletes keys the bundle no longer contains;
    3. records the bundle in `platform.doc_bundles`.

  A downgrade with a different checksum installs the older docs the same way.
  A failed load leaves the previous docs searchable and makes the `docs-search`
  core health check unhealthy. When the source is known, the loader also records
  the error on its bundle row.
  """

  alias ServiceRadar.Docs.Bundle
  alias ServiceRadar.Docs.Ranking
  alias ServiceRadar.Observability.TripwireHealth
  alias ServiceRadar.Repo

  require Logger

  @health_check "docs-search"
  @default_dir "/usr/share/serviceradar/docs_bundles"
  @batch_size 500
  @load_timeout to_timeout(minute: 5)

  @type outcome :: :loaded | :unchanged
  @type report :: %{
          dir: String.t(),
          ranking: Ranking.mode(),
          loaded: [String.t()],
          unchanged: [String.t()],
          failed: [%{bundle: String.t(), error: String.t()}]
        }

  @upsert_chunks_sql """
  INSERT INTO platform.doc_chunks AS c (
    source, chunk_key, url, title, heading_path, body, content_hash, node_id, parent_id,
    position, sidebar_placements, summary, updated_at
  )
  SELECT
    $1, x.chunk_key, x.url, x.title,
    ARRAY(SELECT jsonb_array_elements_text(coalesce(x.heading_path, '[]'::jsonb))),
    x.body, x.content_hash, x.node_id, coalesce(x.parent_id, ''), x.position,
    coalesce(x.sidebar_placements, '[]'::jsonb), x.summary, now()
  FROM jsonb_to_recordset($2::jsonb) AS x(
    chunk_key text, url text, title text, heading_path jsonb, body text, content_hash text,
    node_id text, parent_id text, position integer, sidebar_placements jsonb, summary text
  )
  ON CONFLICT (source, chunk_key) DO UPDATE SET
    url = EXCLUDED.url,
    title = EXCLUDED.title,
    heading_path = EXCLUDED.heading_path,
    body = EXCLUDED.body,
    node_id = EXCLUDED.node_id,
    parent_id = EXCLUDED.parent_id,
    position = EXCLUDED.position,
    sidebar_placements = EXCLUDED.sidebar_placements,
    summary = EXCLUDED.summary,
    embedding = CASE WHEN c.content_hash = EXCLUDED.content_hash THEN c.embedding END,
    embedding_model = CASE WHEN c.content_hash = EXCLUDED.content_hash THEN c.embedding_model END,
    content_hash = EXCLUDED.content_hash,
    updated_at = now()
  WHERE (c.url, c.title, c.heading_path, c.body, c.content_hash, c.node_id, c.parent_id,
         c.position, c.sidebar_placements, c.summary)
    IS DISTINCT FROM
        (EXCLUDED.url, EXCLUDED.title, EXCLUDED.heading_path, EXCLUDED.body,
         EXCLUDED.content_hash, EXCLUDED.node_id, EXCLUDED.parent_id, EXCLUDED.position,
         EXCLUDED.sidebar_placements, EXCLUDED.summary)
  """

  @delete_missing_sql """
  DELETE FROM platform.doc_chunks WHERE source = $1 AND NOT (chunk_key = ANY($2::text[]))
  """

  @upsert_bundle_sql """
  INSERT INTO platform.doc_bundles (source, version, commit, sha256, chunk_count, loaded_at)
  VALUES ($1, $2, $3, $4, $5, now())
  ON CONFLICT (source) DO UPDATE SET
    version = EXCLUDED.version,
    commit = EXCLUDED.commit,
    sha256 = EXCLUDED.sha256,
    chunk_count = EXCLUDED.chunk_count,
    loaded_at = now(),
    last_error = NULL,
    last_error_at = NULL
  """

  @refresh_bundle_sql """
  UPDATE platform.doc_bundles
  SET version = $2, commit = $3, last_error = NULL, last_error_at = NULL
  WHERE source = $1
  """

  @record_failure_sql """
  INSERT INTO platform.doc_bundles (source, last_error, last_error_at)
  VALUES ($1, $2, now())
  ON CONFLICT (source) DO UPDATE SET last_error = EXCLUDED.last_error, last_error_at = now()
  """

  def child_spec(opts) do
    %{
      id: __MODULE__,
      start: {Task, :start_link, [fn -> run(opts) end]},
      restart: :temporary
    }
  end

  @doc """
  Loads every `*.tar` bundle in the bundle directory, sets up BM25 where possible and
  records the `docs-search` health check.

  Options: `:dir` (default `config :serviceradar_core, :docs_bundle_dir`) and
  `:record_health` (a 4-arity function with the `TripwireHealth.record/4` contract).
  """
  @spec run(keyword()) :: report()
  def run(opts \\ []) do
    dir =
      Keyword.get(opts, :dir) ||
        Application.get_env(:serviceradar_core, :docs_bundle_dir, @default_dir)

    record_health = Keyword.get(opts, :record_health, &TripwireHealth.record/4)

    results = dir |> bundle_paths() |> Enum.map(&{Path.basename(&1), load(&1)})
    ranking = Ranking.ensure_bm25_indexes()
    report = summarize(dir, results, ranking)
    report_health(report, record_health)
    report
  end

  @doc "Loads one bundle file."
  @spec load(Path.t()) :: {:ok, String.t(), outcome()} | {:error, String.t()}
  def load(path) do
    case Bundle.read(path) do
      {:ok, manifest, chunks} -> install(manifest, chunks)
      {:error, nil, reason} -> {:error, reason}
      {:error, source, reason} -> fail(source, reason)
    end
  end

  defp bundle_paths(dir) do
    case File.ls(dir) do
      {:ok, names} ->
        names
        |> Enum.filter(&String.ends_with?(&1, ".tar"))
        |> Enum.sort()
        |> Enum.map(&Path.join(dir, &1))

      {:error, _reason} ->
        []
    end
  end

  defp install(%{source: source} = manifest, chunks) do
    result =
      Repo.transaction(fn -> install_in_transaction(manifest, chunks) end, timeout: @load_timeout)

    case result do
      {:ok, outcome} -> {:ok, source, outcome}
      {:error, reason} -> fail(source, inspect(reason))
    end
  rescue
    error -> fail(source, Exception.message(error))
  end

  defp install_in_transaction(manifest, chunks) do
    Repo.query!("SELECT pg_advisory_xact_lock(hashtextextended($1, 0))", [
      "serviceradar.docs_bundle:" <> manifest.source
    ])

    case Repo.query!("SELECT sha256 FROM platform.doc_bundles WHERE source = $1", [
           manifest.source
         ]) do
      %{rows: [[sha256]]} when sha256 == manifest.sha256 ->
        # Same docs. Refresh the metadata (a new release with unchanged docs) and
        # clear any error a failed attempt at a different bundle left behind.
        Repo.query!(@refresh_bundle_sql, [manifest.source, manifest.version, manifest.commit])
        :unchanged

      _missing_or_different ->
        chunks
        |> Enum.chunk_every(@batch_size)
        |> Enum.each(&Repo.query!(@upsert_chunks_sql, [manifest.source, &1]))

        Repo.query!(@delete_missing_sql, [manifest.source, Enum.map(chunks, & &1["chunk_key"])])

        Repo.query!(@upsert_bundle_sql, [
          manifest.source,
          manifest.version,
          manifest.commit,
          manifest.sha256,
          manifest.chunk_count
        ])

        :loaded
    end
  end

  defp fail(source, message) do
    Logger.warning("Docs bundle load failed; previous docs stay searchable",
      source: source,
      reason: message
    )

    case Repo.query(@record_failure_sql, [source, String.slice(message, 0, 2_000)]) do
      {:ok, _result} ->
        :ok

      {:error, error} ->
        Logger.warning("Could not record docs bundle failure", reason: inspect(error))
    end

    {:error, "#{source}: #{message}"}
  end

  defp summarize(dir, results, ranking) do
    Enum.reduce(results, %{dir: dir, ranking: ranking, loaded: [], unchanged: [], failed: []}, fn
      {_file, {:ok, source, :loaded}}, acc ->
        %{acc | loaded: acc.loaded ++ [source]}

      {_file, {:ok, source, :unchanged}}, acc ->
        %{acc | unchanged: acc.unchanged ++ [source]}

      {file, {:error, error}}, acc ->
        %{acc | failed: acc.failed ++ [%{bundle: file, error: error}]}
    end)
  end

  defp report_health(report, record_health) do
    warnings = warnings(report)

    if warnings == [] do
      Logger.info("Docs bundles installed",
        loaded: report.loaded,
        unchanged: report.unchanged,
        ranking: report.ranking
      )
    else
      Logger.warning("Docs search is degraded", reasons: warnings)
    end

    metadata = %{
      "ranking" => Atom.to_string(report.ranking),
      "loaded" => report.loaded,
      "unchanged" => report.unchanged,
      "failed" => Enum.map(report.failed, &Map.new(&1, fn {k, v} -> {Atom.to_string(k), v} end)),
      "warnings" => warnings
    }

    record_health.(@health_check, warnings == [], metadata, refresh_metadata: true)
  end

  defp warnings(report) do
    failed = Enum.map(report.failed, &"bundle #{&1.bundle} failed to load: #{&1.error}")

    empty =
      if report.loaded == [] and report.unchanged == [] and report.failed == [],
        do: ["no docs bundles found in #{report.dir}"],
        else: []

    ranking =
      if report.ranking == :bm25,
        do: [],
        else: [
          "pg_textsearch is not available; docs search ranks with ts_rank_cd instead of BM25"
        ]

    failed ++ empty ++ ranking
  end
end
