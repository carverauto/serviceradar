defmodule ServiceRadar.Docs.Ranking do
  @moduledoc """
  Which ranking docs search uses, and setting up BM25 where it can.

  BM25 through pg_textsearch is the intended ranking. pg_textsearch only works when
  the CNPG image carries it and `shared_preload_libraries` lists it, and creating the
  extension may need a superuser. Where any of that is missing, search ranks with
  PostgreSQL's built-in `ts_rank_cd` and `ServiceRadar.Docs.health/0` reports it.
  Operators must drop both BM25 indexes before disabling preload or removing
  `pg_textsearch`, or PostgreSQL will reject even the fallback query.
  """

  alias ServiceRadar.Repo

  require Logger

  @body_index "doc_chunks_body_bm25"
  @title_index "doc_chunks_title_bm25"

  # The library defines this setting only when PostgreSQL preloads it, and any role
  # can read it. `shared_preload_libraries` itself needs `pg_read_all_settings`, which
  # the application role does not have, so asking for it always fell back to ts_rank_cd.
  @preloaded "current_setting('pg_textsearch.library_version', true) IS NOT NULL"

  # The 20261220090000 migration runs the same statement with the older preload check.
  # Where that check fails, this creates the indexes at startup.
  @ensure_sql """
  DO $$
  BEGIN
    IF EXISTS (SELECT 1 FROM pg_available_extensions WHERE name = 'pg_textsearch')
       AND #{@preloaded}
    THEN
      CREATE EXTENSION IF NOT EXISTS pg_textsearch WITH SCHEMA platform;
    END IF;

    IF EXISTS (SELECT 1 FROM pg_extension WHERE extname = 'pg_textsearch') THEN
      CREATE INDEX IF NOT EXISTS doc_chunks_body_bm25 ON platform.doc_chunks
        USING bm25 (body) WITH (text_config = 'english');
      CREATE INDEX IF NOT EXISTS doc_chunks_title_bm25 ON platform.doc_chunks
        USING bm25 (title) WITH (text_config = 'english');
    END IF;
  EXCEPTION
    WHEN OTHERS THEN
      RAISE WARNING 'Docs search BM25 indexes not created: %', SQLERRM;
  END
  $$;
  """

  @mode_sql """
  SELECT
    #{@preloaded}
    AND to_regclass('platform.#{@body_index}') IS NOT NULL
    AND to_regclass('platform.#{@title_index}') IS NOT NULL
  """

  @type mode :: :bm25 | :ts_rank_cd

  @doc "Index names, for `to_bm25query/2`."
  def body_index, do: @body_index
  def title_index, do: @title_index

  @doc "The ranking search uses right now."
  @spec mode() :: mode()
  def mode do
    case Repo.query(@mode_sql, []) do
      {:ok, %{rows: [[true]]}} -> :bm25
      {:ok, _result} -> :ts_rank_cd
      {:error, _error} -> :ts_rank_cd
    end
  end

  @doc """
  Creates the extension and BM25 indexes where the cluster allows it, then returns
  the resulting mode. Never raises for a missing extension or privilege.
  """
  @spec ensure_bm25_indexes() :: mode()
  def ensure_bm25_indexes do
    case Repo.query(@ensure_sql, []) do
      {:ok, _result} ->
        :ok

      {:error, error} ->
        Logger.warning("Docs search could not check BM25 indexes", reason: inspect(error))
    end

    mode()
  end
end
