defmodule ServiceRadarWebNG.MobileQueriesDbTest do
  @moduledoc """
  Runs every query the mobile apps send against a migrated database.

  The texts come from `contracts/mobile/*queries.json`, so a query or a file added there
  is covered without a change here. `//rust/srql:srql_lib_test` proves only that a text
  compiles; whether Postgres accepts the statement shows up here.

  This database has no warehouse. SRQL must refuse the entities that only the warehouse
  serves, and only those. The other telemetry entities run in their Postgres form, which
  says nothing about their StarRocks form.
  """
  use ServiceRadarWebNG.DataCase, async: false

  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNG.AshTestHelpers
  alias ServiceRadarWebNG.SRQL

  @moduletag :web_ng_shared_fixture_db

  @files Path.expand("../../../../contracts/mobile/*queries.json", __DIR__)

  # Written by hand: taken from the router, a dataset that loses its Postgres form by
  # mistake would pass.
  @warehouse_entities ~w(flows)

  test "the database accepts every query of the mobile apps" do
    scope = Scope.for_user(AshTestHelpers.admin_user_fixture())

    unexpected =
      for {name, text} <- queries(), answer = run(text, scope), not expected?(text, answer) do
        "#{name}: #{describe(answer)}\n  #{text}"
      end

    assert unexpected == [], Enum.join(unexpected, "\n\n")
  end

  defp queries do
    assert [_ | _] = files = Path.wildcard(@files)
    Enum.flat_map(files, &queries/1)
  end

  # An entry of another shape raises instead of being left out.
  defp queries(file) do
    assert [_ | _] = entries = file |> File.read!() |> Jason.decode!()
    Enum.map(entries, fn %{"id" => id, "text" => text} -> {"#{Path.basename(file)} #{id}", text} end)
  end

  defp expected?(text, answer) do
    [_, entity] = Regex.run(~r/^in:(\w+)/, text)

    if entity in @warehouse_entities,
      do: answer == {:error, :starrocks_required},
      else: match?({:ok, _}, answer)
  end

  # Postgrex raises for a parameter that does not fit its column.
  defp run(text, scope) do
    SRQL.query(text, %{scope: scope})
  rescue
    error -> {:error, error}
  end

  defp describe({:error, error}) when is_exception(error), do: Exception.message(error)
  defp describe({:error, reason}), do: inspect(reason)
  defp describe({:ok, _}), do: "answered without the warehouse"
end
