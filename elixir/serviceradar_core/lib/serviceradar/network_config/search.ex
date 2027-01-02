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
        config_format = Keyword.get(opts, :config_format)
        transport_used = Keyword.get(opts, :transport_used)
        yang_path = Keyword.get(opts, :yang_path)

        run_query(
          scope,
          trimmed,
          stanza_kind,
          device_uid,
          config_format,
          transport_used,
          yang_path,
          limit
        )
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

  defp run_query(
         :revisions,
         query,
         _stanza_kind,
         device_uid,
         config_format,
         transport_used,
         yang_path,
         limit
       ) do
    like_pattern = "%" <> escape_like(query) <> "%"

    {transport_clause, transport_val} =
      transport_filter_sql(transport_used, "$5", "r.transport_used")

    yang_prefix = if is_binary(yang_path) and yang_path != "", do: escape_like(yang_path) <> "%"

    score_expr =
      if mode() == :bm25,
        do: "(r.body_searchable <@> to_bm25query($1, 'platform.#{@rev_bm25_index}'))::float8",
        else: "ts_rank_cd(r.body_tsv, plainto_tsquery('simple', $1))::float8"

    order_dir = if mode() == :bm25, do: "ASC", else: "DESC"

    sql = """
    SELECT r.id::text, r.device_uid, r.config_kind, r.vendor_syntax, r.config_format, r.transport_used, r.content_hash,
           r.retrieved_at, #{score_expr} AS score,
           left(r.body_searchable, 2000) AS snippet
    FROM platform.network_config_revisions r
    WHERE ($2::text IS NULL OR r.device_uid = $2)
      AND ($4::text IS NULL OR r.config_format = $4)
      AND #{transport_clause}
      AND ($6::text IS NULL OR EXISTS (
        SELECT 1 FROM platform.network_config_stanzas s
        WHERE s.revision_id = r.id AND s.yang_path LIKE $6 ESCAPE '\\'
      ))
      AND (r.body_tsv @@ plainto_tsquery('simple', $1) OR r.body_searchable ILIKE $3 ESCAPE '\\')
    ORDER BY score #{order_dir}, r.retrieved_at DESC
    LIMIT $7
    """

    query_rows(
      sql,
      [query, device_uid, like_pattern, config_format, transport_val, yang_prefix, limit],
      &revision_row/1
    )
  end

  defp run_query(
         :stanzas,
         query,
         stanza_kind,
         device_uid,
         config_format,
         transport_used,
         yang_path,
         limit
       ) do
    like_pattern = "%" <> escape_like(query) <> "%"
    yang_prefix = if is_binary(yang_path) and yang_path != "", do: escape_like(yang_path) <> "%"

    {transport_clause, transport_val} =
      transport_filter_sql(transport_used, "$7", "r.transport_used")

    score_expr =
      if mode() == :bm25,
        do: "(s.body_searchable <@> to_bm25query($1, 'platform.#{@stanza_bm25_index}'))::float8",
        else: "ts_rank_cd(s.body_tsv, plainto_tsquery('simple', $1))::float8"

    order_dir = if mode() == :bm25, do: "ASC", else: "DESC"

    sql = """
    SELECT s.id::text, s.revision_id::text, s.device_uid, s.stanza_kind, s.stanza_key,
           s.parent_stanza_key, s.line_start, s.line_end, s.body_hash, s.config_format, s.yang_path,
           #{score_expr} AS score,
           left(s.body_searchable, 2000) AS snippet
    FROM platform.network_config_stanzas s
    JOIN platform.network_config_revisions r ON r.id = s.revision_id
    WHERE ($2::text IS NULL OR s.stanza_kind = $2)
      AND ($3::text IS NULL OR s.device_uid = $3)
      AND ($5::text IS NULL OR s.config_format = $5)
      AND ($6::text IS NULL OR s.yang_path LIKE $6 ESCAPE '\\')
      AND #{transport_clause}
      AND (s.body_tsv @@ plainto_tsquery('simple', $1) OR s.body_searchable ILIKE $4 ESCAPE '\\')
    ORDER BY score #{order_dir}, s.device_uid ASC
    LIMIT $8
    """

    query_rows(
      sql,
      [
        query,
        stanza_kind,
        device_uid,
        like_pattern,
        config_format,
        yang_prefix,
        transport_val,
        limit
      ],
      &stanza_row/1
    )
  end

  defp transport_filter_sql("unknown", param, col),
    do: {"(#{param}::text = 'unknown' AND #{col} IS NULL)", "unknown"}

  defp transport_filter_sql(nil, param, col),
    do: {"(#{param}::text IS NULL OR #{col} = #{param})", nil}

  defp transport_filter_sql("", param, col),
    do: {"(#{param}::text IS NULL OR #{col} = #{param})", nil}

  defp transport_filter_sql(val, param, col), do: {"#{col} = #{param}", val}

  defp query_rows(sql, params, mapper) do
    case Repo.query(sql, params) do
      {:ok, %{rows: rows}} -> {:ok, Enum.map(rows, mapper)}
      {:error, reason} -> {:error, reason}
    end
  end

  defp revision_row([
         id,
         device_uid,
         config_kind,
         vendor_syntax,
         cfg_fmt,
         transport,
         hash,
         retrieved_at,
         score,
         body
       ]) do
    %{
      id: id,
      device_uid: device_uid,
      config_kind: config_kind,
      vendor_syntax: vendor_syntax,
      config_format: cfg_fmt,
      transport_used: transport,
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
         cfg_fmt,
         yang_path,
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
      config_format: cfg_fmt,
      yang_path: yang_path,
      score: score,
      snippet: body
    }
  end
end
