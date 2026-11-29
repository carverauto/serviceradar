defmodule ServiceRadar.Analytics.StarRocks.MySQLTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.Analytics.StarRocks.MySQL

  @moduletag :db_free

  # StarRocks reads a SET_VAR hint placed right after the outermost statement's
  # SELECT, INSERT or DELETE keyword; after a leading WITH clause that is the
  # final statement, not a CTE body, whose hint it ignores
  # (docs.starrocks.io, "Query hints"). query_timeout bounds a read and
  # insert_timeout an INSERT or DELETE ("System variables"), in whole seconds.
  describe "a statement with its own timeout" do
    test "a CTE query carries the hint on its final SELECT, not inside the CTE" do
      sql =
        "WITH recent AS (SELECT id FROM flows WHERE note = 'select (') " <>
          "SELECT id FROM recent"

      assert MySQL.limit_statement(sql, 120_000) ==
               "WITH recent AS (SELECT id FROM flows WHERE note = 'select (') " <>
                 "SELECT /*+ SET_VAR(query_timeout = 120) */ id FROM recent"
    end

    test "a read is bounded by query_timeout, rounded up to whole seconds" do
      assert MySQL.limit_statement("\n  select 1", 30_001) ==
               "\n  select /*+ SET_VAR(query_timeout = 31) */ 1"
    end

    test "an INSERT or DELETE is bounded by insert_timeout as well" do
      assert MySQL.limit_statement("INSERT INTO t SELECT * FROM u", 120_000) ==
               "INSERT /*+ SET_VAR(insert_timeout = 120, query_timeout = 120) */ " <>
                 "INTO t SELECT * FROM u"

      assert MySQL.limit_statement("DELETE FROM t WHERE day < '2000-01-01'", 60_000) ==
               "DELETE /*+ SET_VAR(insert_timeout = 60, query_timeout = 60) */ " <>
                 "FROM t WHERE day < '2000-01-01'"
    end

    test "an unbounded caller gets StarRocks' maximum limit" do
      assert MySQL.limit_statement("SELECT 1", :infinity) ==
               "SELECT /*+ SET_VAR(query_timeout = 259200) */ 1"
    end

    test "a statement that takes no hint, or uses the session's limit, is sent unchanged" do
      assert MySQL.limit_statement("ALTER TABLE t ADD COLUMN c INT", 120_000) ==
               "ALTER TABLE t ADD COLUMN c INT"

      assert MySQL.limit_statement("SELECT 1", 15_000) == "SELECT 1"
    end
  end
end
