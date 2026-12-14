defmodule ServiceRadar.Analytics.StarRocks.SchemaTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.Analytics.StarRocks.Schema

  @moduletag :db_free

  test "shipped migrations are ordered, uniquely versioned and free of comments" do
    migrations = Schema.migrations()
    versions = Enum.map(migrations, & &1.version)

    assert 1 in versions
    assert versions == Enum.sort(versions)
    assert versions == Enum.uniq(versions)

    for migration <- migrations do
      assert migration.statements != [], "#{migration.name} has no statements"
      assert migration.checksum =~ ~r/^[0-9a-f]{64}$/

      for statement <- migration.statements do
        # The Frontend rejects a comment that arrives as its own statement.
        refute statement =~ ~r/^\s*--/m
        refute String.ends_with?(statement, ";")
      end
    end
  end

  # A distribution change the migrator does not recognise would be sent as a
  # plain statement: an optimize job it never waits for, colliding with the
  # next ALTER. And a fresh install, whose CREATE already has the count, must
  # find nothing to rewrite.
  test "every shipped bucket change is recognised and matches its table's CREATE" do
    statements = Enum.flat_map(Schema.migrations(), & &1.statements)

    created =
      for statement <- statements,
          [_, table, count] <-
            [
              Regex.run(
                ~r/^CREATE TABLE IF NOT EXISTS serviceradar\.(\w+) .*DISTRIBUTED BY HASH\([^)]*\) BUCKETS (\d+)/s,
                statement
              )
            ],
          reduce: %{} do
        acc -> Map.put(acc, table, String.to_integer(count))
      end

    changes = Enum.filter(statements, &(&1 =~ ~r/^ALTER TABLE \S+ DISTRIBUTED BY/))
    assert changes != []

    for statement <- changes do
      assert {:ok, {table, count, _kind}} = Schema.redistribute(statement)

      assert created[table] == count,
             "#{table}: CREATE has #{created[table]} buckets, #{statement}"
    end
  end

  test "every shipped column-type modification is recognised and matches its table's CREATE" do
    statements = Enum.flat_map(Schema.migrations(), & &1.statements)

    created = created_columns(statements)
    modifications = Enum.filter(statements, &(&1 =~ ~r/^ALTER TABLE \S+ MODIFY COLUMN/))
    assert modifications != []

    for statement <- modifications do
      assert {:ok, {table, column, type}} = Schema.modify_column(statement)

      assert created[{table, column}] == type,
             "#{table}.#{column}: CREATE has #{created[{table, column}]}, #{statement}"
    end
  end

  # A column a table's CREATE and an ALTER both declare comes from the CREATE on a
  # fresh install and from the ALTER on an existing one, so a different type makes
  # two installs of the same release disagree. The MODIFYs above own the type of a
  # column they change.
  test "every shipped added column matches its table's CREATE" do
    statements = Enum.flat_map(Schema.migrations(), & &1.statements)
    created = created_columns(statements)

    modified =
      for statement <- statements,
          {:ok, {table, column, _type}} <- [Schema.modify_column(statement)] do
        {table, column}
      end

    added =
      for statement <- statements,
          [_, table, column, type] <- [
            Regex.run(
              ~r/^ALTER TABLE serviceradar\.(\w+) ADD COLUMN `?(\w+)`?\s+([A-Z]+(?:\(\d+\))?)/,
              statement
            )
          ],
          {table, column} not in modified,
          is_map_key(created, {table, column}),
          do: {table, column, String.downcase(type)}

    assert added != []

    for {table, column, type} <- added do
      assert created[{table, column}] == type,
             "#{table}.#{column}: CREATE has #{created[{table, column}]}, ADD COLUMN #{type}"
    end
  end

  defp created_columns(statements) do
    for statement <- statements,
        [_, table] <- [
          Regex.run(~r/^CREATE TABLE IF NOT EXISTS serviceradar\.(\w+) \(/, statement)
        ],
        [_, column, type] <- Regex.scan(~r/^\s+`?(\w+)`?\s+([A-Z]+(?:\(\d+\))?)/m, statement),
        reduce: %{} do
      acc -> Map.put(acc, {table, column}, String.downcase(type))
    end
  end

  test "statements drops comment lines and splits on terminators" do
    sql = """
    -- Leading header the Frontend would reject.
    CREATE DATABASE IF NOT EXISTS serviceradar;

    CREATE TABLE IF NOT EXISTS serviceradar.t (
      -- a column note
      id INT
    );
    """

    assert Schema.statements(sql) == [
             "CREATE DATABASE IF NOT EXISTS serviceradar",
             "CREATE TABLE IF NOT EXISTS serviceradar.t (\n  id INT\n)"
           ]
  end

  test "retarget rewrites the database and replication factor" do
    assert Schema.retarget("CREATE DATABASE IF NOT EXISTS serviceradar", "lab", 1) ==
             "CREATE DATABASE IF NOT EXISTS lab"

    statement = ~s|CREATE TABLE serviceradar.logs (id INT) PROPERTIES ("replication_num" = "3")|

    assert Schema.retarget(statement, "lab", 1) ==
             ~s|CREATE TABLE lab.logs (id INT) PROPERTIES ("replication_num" = "1")|

    assert Schema.retarget(statement, "serviceradar", 3) == statement
  end

  test "retarget refuses a database name that is not an identifier" do
    assert_raise ArgumentError, fn -> Schema.retarget("SELECT 1", "lab; DROP DATABASE x", 1) end
  end

  test "add_column recognises plain and backticked columns only" do
    assert Schema.add_column("ALTER TABLE serviceradar.events ADD COLUMN status_id INT NULL") ==
             {:ok, {"events", "status_id"}}

    assert Schema.add_column(
             "ALTER TABLE serviceradar.flows ADD COLUMN `partition` VARCHAR(128) NULL"
           ) ==
             {:ok, {"flows", "partition"}}

    assert Schema.add_column("DROP MATERIALIZED VIEW IF EXISTS serviceradar.flows_hourly") ==
             :error
  end

  test "build rejects misnamed files and duplicate versions" do
    assert_raise ArgumentError, fn -> Schema.build([{"notes.sql", "SELECT 1;"}]) end

    assert_raise ArgumentError, fn ->
      Schema.build([{"0001_a.sql", "SELECT 1;"}, {"0001_b.sql", "SELECT 2;"}])
    end
  end
end
