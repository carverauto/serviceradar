defmodule ServiceRadar.Repo.Migrations.CreateDocsSearchTables do
  @moduledoc """
  Deployment-wide product docs for docs search (OpenSpec add-docs-retrieval).

  Docs are reference data, like the provider and OUI datasets, so they live in the
  shared `platform` schema and hold no tenant data. `ServiceRadar.Docs.BundleLoader`
  fills them from the bundles shipped in the core-elx image.

  Ranking uses pg_textsearch BM25 indexes when the extension is installed and
  preloaded. pg_textsearch only loads from shared_preload_libraries, clusters pick
  it up when they move to the CNPG image that carries it, and it is not a trusted
  extension, so creating it may need a superuser. This migration therefore creates
  the extension and its indexes only where that already works and never fails on
  it. `ServiceRadar.Docs.Ranking.ensure_bm25_indexes/0` repeats the step at every
  core-elx start, so a cluster that gains the extension later gets the indexes without
  another migration. Until then search ranks with ts_rank_cd over the tsvector
  columns below and reports a health warning.
  """
  use Ecto.Migration

  def up do
    execute("""
    CREATE TABLE platform.doc_bundles (
      source text PRIMARY KEY,
      version text,
      commit text,
      sha256 text,
      chunk_count integer NOT NULL DEFAULT 0 CHECK (chunk_count >= 0),
      loaded_at timestamptz,
      last_error text,
      last_error_at timestamptz
    )
    """)

    execute("""
    CREATE TABLE platform.doc_chunks (
      id bigserial PRIMARY KEY,
      source text NOT NULL,
      chunk_key text NOT NULL,
      url text NOT NULL,
      title text NOT NULL,
      heading_path text[] NOT NULL DEFAULT '{}',
      body text NOT NULL,
      content_hash text NOT NULL,
      node_id text NOT NULL,
      parent_id text NOT NULL DEFAULT '',
      position integer NOT NULL,
      sidebar_placements jsonb NOT NULL DEFAULT '[]'::jsonb,
      summary text,
      embedding vector(1024),
      embedding_model text,
      title_tsv tsvector GENERATED ALWAYS AS (to_tsvector('english', title)) STORED,
      body_tsv tsvector GENERATED ALWAYS AS (to_tsvector('english', body)) STORED,
      updated_at timestamptz NOT NULL DEFAULT now(),
      CONSTRAINT doc_chunks_source_chunk_key UNIQUE (source, chunk_key)
    )
    """)

    execute("CREATE INDEX doc_chunks_node_id ON platform.doc_chunks (node_id)")
    execute("CREATE INDEX doc_chunks_source_parent ON platform.doc_chunks (source, parent_id)")
    execute("CREATE INDEX doc_chunks_title_tsv ON platform.doc_chunks USING gin (title_tsv)")
    execute("CREATE INDEX doc_chunks_body_tsv ON platform.doc_chunks USING gin (body_tsv)")

    execute("""
    CREATE INDEX doc_chunks_embedding_hnsw ON platform.doc_chunks
    USING hnsw (embedding vector_cosine_ops)
    """)

    # Kept inline rather than calling application code, so this migration keeps its
    # meaning when that code changes. Same statement as Ranking.ensure_bm25_indexes/0.
    execute("""
    DO $$
    BEGIN
      IF EXISTS (SELECT 1 FROM pg_available_extensions WHERE name = 'pg_textsearch')
         AND 'pg_textsearch' = ANY (
           string_to_array(translate(current_setting('shared_preload_libraries'), ' "', ''), ',')
         )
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
    """)
  end

  def down do
    execute("DROP TABLE IF EXISTS platform.doc_chunks")
    execute("DROP TABLE IF EXISTS platform.doc_bundles")
  end
end
