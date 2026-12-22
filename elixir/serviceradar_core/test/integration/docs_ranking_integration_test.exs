defmodule ServiceRadar.DocsRankingIntegrationTest do
  # Creates and drops indexes, so it can't run beside other tests. The sandbox rolls
  # everything back.
  use ServiceRadar.DataCase, async: false

  alias ServiceRadar.Docs.Ranking
  alias ServiceRadar.Repo

  @moduletag :integration

  # The application role has no `pg_read_all_settings`, so it can't see
  # `shared_preload_libraries`. What it can see is the setting pg_textsearch defines
  # when it is preloaded, with both indexes in place.
  setup do
    %{rows: [[version]]} =
      Repo.query!("SELECT current_setting('pg_textsearch.library_version', true)")

    # The test database may run an image without pg_textsearch.
    if version in [nil, ""], do: Repo.query!("SET LOCAL pg_textsearch.library_version = '1.6.1'")

    for index <- [Ranking.body_index(), Ranking.title_index()] do
      Repo.query!("CREATE INDEX IF NOT EXISTS #{index} ON platform.doc_chunks (id)")
    end

    :ok
  end

  test "ranks with BM25 when the library is preloaded and both indexes exist" do
    assert Ranking.mode() == :bm25
  end

  test "ranks with ts_rank_cd when either index is missing" do
    for index <- [Ranking.body_index(), Ranking.title_index()] do
      Repo.query!("SAVEPOINT before_drop")
      Repo.query!("DROP INDEX platform.#{index}")
      assert Ranking.mode() == :ts_rank_cd
      Repo.query!("ROLLBACK TO SAVEPOINT before_drop")
    end

    assert Ranking.mode() == :bm25
  end
end
