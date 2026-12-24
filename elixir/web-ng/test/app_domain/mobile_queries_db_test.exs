defmodule ServiceRadarWebNG.MobileQueriesDbTest do
  @moduledoc """
  Runs every query the mobile apps send against a migrated database.

  The texts come from `contracts/mobile/*queries.json`, so a query or a file added there
  is covered without a change here. `//rust/srql:srql_lib_test` proves only that a text
  compiles; whether Postgres accepts the statement shows up here.

  This database has no warehouse. An entity that only the warehouse serves is therefore
  not executed: the test checks that SRQL says so. The other telemetry entities run in
  their Postgres form, which says nothing about their StarRocks form.
  """
  use ServiceRadarWebNG.DataCase, async: false

  alias ServiceRadar.Analytics.StarRocks.Readers
  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNG.AshTestHelpers
  alias ServiceRadarWebNG.SRQL

  @moduletag :web_ng_shared_fixture_db

  @files Path.expand("../../../../contracts/mobile/*queries.json", __DIR__)

  test "the database accepts every query of the mobile apps" do
    scope = Scope.for_user(AshTestHelpers.admin_user_fixture())
    {warehouse, database} = Enum.split_with(queries(), fn {_name, text} -> warehouse_only?(text) end)

    refused = for {name, text} <- database, {:error, reason} <- [run(text, scope)], do: {name, text, reason}

    assert refused == [], Enum.map_join(refused, "\n\n", &describe/1)

    for {name, text} <- warehouse do
      assert run(text, scope) == {:error, :starrocks_required}, name
    end
  end

  defp queries do
    assert [_ | _] = files = Path.wildcard(@files)

    for file <- files, %{"id" => id, "text" => text} <- file |> File.read!() |> Jason.decode!() do
      {"#{Path.basename(file)} #{id}", text}
    end
  end

  defp warehouse_only?(text) do
    text |> Readers.entity_for_query() |> Readers.mode_for() == {:error, :starrocks_required}
  end

  # Postgrex raises for a parameter that does not fit its column.
  defp run(text, scope) do
    SRQL.query(text, %{scope: scope})
  rescue
    error -> {:error, error}
  end

  defp describe({name, text, reason}) do
    message = if is_exception(reason), do: Exception.message(reason), else: inspect(reason)
    "#{name}: #{message}\n  #{text}"
  end
end
