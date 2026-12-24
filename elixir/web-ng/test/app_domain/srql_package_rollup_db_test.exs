defmodule ServiceRadarWebNG.SRQLPackageRollupDbTest do
  @moduledoc """
  The `rollup_stats:` queries of `in:endpoint_packages` with filters and time ranges, as
  Postgres answers them.
  """
  use ExUnit.Case, async: false

  alias Ecto.Adapters.SQL.Sandbox
  alias ServiceRadar.Repo
  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNG.SRQL

  @moduletag :web_ng_shared_fixture_db

  @scope %Scope{user: nil, permissions: MapSet.new(["devices.view"])}

  setup do
    :ok = Sandbox.checkout(Repo)
    Sandbox.mode(Repo, {:shared, self()})

    %{name: "example-#{System.unique_integer([:positive])}"}
  end

  test "the current counts are those of the packages that match", %{name: name} do
    other = name <> "-other"

    insert("endpoint_inventory_current_package_counts", [
      %{coordinate_hash: name, package_manager: "dpkg", name: name, cpes: [cpe(name)], host_count: 3},
      %{coordinate_hash: other, package_manager: "dpkg", name: other, cpes: [cpe(other)], host_count: 5}
    ])

    insert("endpoint_inventory_current_cpe_counts", [
      %{cpe: cpe(name), host_count: 3},
      %{cpe: cpe(other), host_count: 5}
    ])

    for {filters, counts} <- [
          {~s|current_counts name:"#{name}"|, [3]},
          {~s|current_counts manager:"dpkg" name:("#{name}","#{other}")|, [5, 3]},
          {~s|current_counts cpe:"#{cpe(name)}"|, [3]},
          {~s|current_cpe_counts cpe:"#{cpe(name)}"|, [3]}
        ] do
      assert {:ok, %{"results" => rows}} = query(filters), filters
      assert Enum.map(rows, & &1["host_count"]) == counts, filters
    end
  end

  # The hourly views show only what a refresh has stored, and a refresh cannot run in the
  # transaction of a test. What is left to prove is that Postgres accepts the statement.
  test "the database accepts the hourly counts of a time range", %{name: name} do
    for filters <- [
          ~s|package_counts_hourly manager:"dpkg" name:"#{name}" time:last_24h|,
          ~s|cpe_counts_hourly cpe:"#{cpe(name)}" time:last_24h|
        ] do
      assert {:ok, %{"results" => []}} = query(filters), filters
    end
  end

  defp query(filters), do: SRQL.query("in:endpoint_packages rollup_stats:#{filters}", %{scope: @scope})

  defp cpe(name), do: "cpe:2.3:a:example:#{name}:1.0:*:*:*:*:*:*:*"

  defp insert(table, rows) do
    count = length(rows)
    {^count, _} = Repo.insert_all(table, rows, prefix: "platform")
  end
end
