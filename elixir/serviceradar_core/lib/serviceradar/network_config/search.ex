defmodule ServiceRadar.NetworkConfig.Search do
  @moduledoc """
  RBAC-gated fleet configuration search over secret-scrubbed `body_searchable`
  projections in `platform.network_config_revisions` and
  `platform.network_config_stanzas` (while stored `body` remains verbatim).

  Uses `pg_textsearch` BM25 (`text_config = 'simple'`) when preloaded and
  automatically falls back to `ts_rank_cd` over generated `tsvector` GIN
  indexes plus `pg_trgm` substring matching. Callers MUST hold
  `ncm.configs.view` (enforced by `authorize_view/1`).
  """

  alias ServiceRadar.Identity.RBAC
  alias ServiceRadar.Repo

  require Logger

  @rev_bm25_index "network_config_revisions_body_bm25"
  @stanza_bm25_index "network_config_stanzas_body_bm25"
  @max_limit 500
  @preloaded "current_setting('pg_textsearch.library_version', true) IS NOT NULL"

  @ensure_sql """
  DO $$
  BEGIN
    IF EXISTS (SELECT 1 FROM pg_available_extensions WHERE name = 'pg_textsearch')
       AND #{@preloaded}
    THEN
      CREATE EXTENSION IF NOT EXISTS pg_textsearch WITH SCHEMA platform;
    END IF;

    IF EXISTS (SELECT 1 FROM pg_extension WHERE extname = 'pg_textsearch') THEN
      CREATE INDEX IF NOT EXISTS #{@rev_bm25_index}
        ON platform.network_config_revisions USING bm25 (body_searchable) WITH (text_config = 'simple');
      CREATE INDEX IF NOT EXISTS #{@stanza_bm25_index}
        ON platform.network_config_stanzas USING bm25 (body_searchable) WITH (text_config = 'simple');
    END IF;
  EXCEPTION
    WHEN OTHERS THEN
      RAISE WARNING 'Network config BM25 indexes not created: %', SQLERRM;
  END
  $$;
  """

  @mode_sql """
  SELECT
    #{@preloaded}
    AND to_regclass('platform.#{@rev_bm25_index}') IS NOT NULL
    AND to_regclass('platform.#{@stanza_bm25_index}') IS NOT NULL
  """

  @type mode :: :bm25 | :ts_rank_cd

  @spec mode() :: mode()
  def mode do
    case Repo.query(@mode_sql, []) do
      {:ok, %{rows: [[true]]}} -> :bm25
      _ -> :ts_rank_cd
    end
  end

  @spec ensure_bm25_indexes() :: mode()
  def ensure_bm25_indexes do
    case Repo.query(@ensure_sql, []) do
      {:ok, _} ->
        :ok

      {:error, error} ->
        Logger.warning("Network config BM25 index check failed", reason: inspect(error))
    end

    mode()
  end

  @spec search(String.t(), map(), keyword()) :: {:ok, [map()]} | {:error, term()}
  def search(query, actor, opts \\ []) when is_binary(query) do
    with :ok <- authorize_view(actor) do
      trimmed = String.trim(query)

      if trimmed == "" do
        {:ok, []}
      else
        scope = Keyword.get(opts, :target, :stanzas)
        limit = opts |> Keyword.get(:limit, 50) |> max(1) |> min(@max_limit)
        stanza_kind = Keyword.get(opts, :stanza_kind)
        device_uid = Keyword.get(opts, :device_uid)

        run_query(scope, trimmed, stanza_kind, device_uid, limit)
      end
    end
  end

  @spec authorize_view(map() | nil) :: :ok | {:error, :forbidden}
  def authorize_view(%{role: :system}), do: :ok

  def authorize_view(actor) when is_map(actor) do
    if RBAC.has_permission?(actor, "ncm.configs.view"), do: :ok, else: {:error, :forbidden}
  end

  def authorize_view(_), do: {:error, :forbidden}

  @spec escape_like(String.t()) :: String.t()
  def escape_like(query) when is_binary(query) do
    query
    |> String.replace("\\", "\\\\")
    |> String.replace("%", "\\%")
    |> String.replace("_", "\\_")
  end

  defp run_query(:revisions, query, _stanza_kind, device_uid, limit) do
    like_pattern = "%" <> escape_like(query) <> "%"

    case mode() do
      :bm25 ->
        sql = """
        SELECT id::text, device_uid, config_kind, vendor_syntax, content_hash,
               retrieved_at, (body_searchable <@> to_bm25query($1, 'platform.#{@rev_bm25_index}'))::float8 AS score,
               left(body_searchable, 2000) AS snippet
        FROM platform.network_config_revisions
        WHERE ($2::text IS NULL OR device_uid = $2)
          AND (body_tsv @@ plainto_tsquery('simple', $1) OR body_searchable ILIKE $3 ESCAPE '\\')
        ORDER BY score ASC, retrieved_at DESC
        LIMIT $4
        """

        query_rows(sql, [query, device_uid, like_pattern, limit], &revision_row/1)

      :ts_rank_cd ->
        sql = """
        SELECT id::text, device_uid, config_kind, vendor_syntax, content_hash,
               retrieved_at, ts_rank_cd(body_tsv, plainto_tsquery('simple', $1))::float8 AS score,
               left(body_searchable, 2000) AS snippet
        FROM platform.network_config_revisions
        WHERE ($2::text IS NULL OR device_uid = $2)
          AND (body_tsv @@ plainto_tsquery('simple', $1) OR body_searchable ILIKE $3 ESCAPE '\\')
        ORDER BY score DESC, retrieved_at DESC
        LIMIT $4
        """

        query_rows(sql, [query, device_uid, like_pattern, limit], &revision_row/1)
    end
  end

  defp run_query(:stanzas, query, stanza_kind, device_uid, limit) do
    like_pattern = "%" <> escape_like(query) <> "%"

    case mode() do
      :bm25 ->
        sql = """
        SELECT id::text, revision_id::text, device_uid, stanza_kind, stanza_key,
               parent_stanza_key, line_start, line_end, body_hash,
               (body_searchable <@> to_bm25query($1, 'platform.#{@stanza_bm25_index}'))::float8 AS score,
               left(body_searchable, 2000) AS snippet
        FROM platform.network_config_stanzas
        WHERE ($2::text IS NULL OR stanza_kind = $2)
          AND ($3::text IS NULL OR device_uid = $3)
          AND (body_tsv @@ plainto_tsquery('simple', $1) OR body_searchable ILIKE $4 ESCAPE '\\')
        ORDER BY score ASC, device_uid ASC
        LIMIT $5
        """

        query_rows(sql, [query, stanza_kind, device_uid, like_pattern, limit], &stanza_row/1)

      :ts_rank_cd ->
        sql = """
        SELECT id::text, revision_id::text, device_uid, stanza_kind, stanza_key,
               parent_stanza_key, line_start, line_end, body_hash,
               ts_rank_cd(body_tsv, plainto_tsquery('simple', $1))::float8 AS score,
               left(body_searchable, 2000) AS snippet
        FROM platform.network_config_stanzas
        WHERE ($2::text IS NULL OR stanza_kind = $2)
          AND ($3::text IS NULL OR device_uid = $3)
          AND (body_tsv @@ plainto_tsquery('simple', $1) OR body_searchable ILIKE $4 ESCAPE '\\')
        ORDER BY score DESC, device_uid ASC
        LIMIT $5
        """

        query_rows(sql, [query, stanza_kind, device_uid, like_pattern, limit], &stanza_row/1)
    end
  end

  defp query_rows(sql, params, mapper) do
    case Repo.query(sql, params) do
      {:ok, %{rows: rows}} -> {:ok, Enum.map(rows, mapper)}
      {:error, reason} -> {:error, reason}
    end
  end

  defp revision_row([id, device_uid, config_kind, vendor_syntax, hash, retrieved_at, score, body]) do
    %{
      id: id,
      device_uid: device_uid,
      config_kind: config_kind,
      vendor_syntax: vendor_syntax,
      content_hash: hash,
      retrieved_at: retrieved_at,
      score: score,
      snippet: body
    }
  end

  defp stanza_row([
         id,
         revision_id,
         device_uid,
         stanza_kind,
         stanza_key,
         parent_stanza_key,
         line_start,
         line_end,
         body_hash,
         score,
         body
       ]) do
    %{
      id: id,
      revision_id: revision_id,
      device_uid: device_uid,
      stanza_kind: stanza_kind,
      stanza_key: stanza_key,
      parent_stanza_key: parent_stanza_key,
      line_start: line_start,
      line_end: line_end,
      body_hash: body_hash,
      score: score,
      snippet: body
    }
  end
end
