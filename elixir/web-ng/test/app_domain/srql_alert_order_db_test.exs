defmodule ServiceRadarWebNG.SRQLAlertOrderDbTest do
  @moduledoc """
  The order of `in:alerts` rows as Postgres returns them.
  """
  use ExUnit.Case, async: false

  alias Ecto.Adapters.SQL.Sandbox
  alias ServiceRadar.Repo
  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNG.SRQL

  @moduletag :web_ng_shared_fixture_db

  @scope %Scope{user: nil, permissions: MapSet.new(["observability.alerts.view"])}

  # The sandbox rolls every row back. The unique source keeps alerts that other
  # tests left in this database out of the result.
  setup do
    :ok = Sandbox.checkout(Repo)
    Sandbox.mode(Repo, {:shared, self()})

    %{source: "alert-order-#{System.unique_integer([:positive])}", now: DateTime.utc_now(:second)}
  end

  test "an emergency comes before a full page of critical and warning alerts", %{source: source, now: now} do
    # In text order, `desc` would fill the page with warnings.
    insert(source, 100, %{severity: "warning", triggered_at: now})
    insert(source, 100, %{severity: "critical", triggered_at: now})
    [emergency] = insert(source, 1, %{severity: "emergency", triggered_at: DateTime.shift(now, hour: -1)})

    rows =
      read(
        "in:alerts status:(pending,escalated,acknowledged) source_id:#{source} " <>
          "sort:severity:desc,status:desc,triggered_at:desc limit:100"
      )

    assert hd(rows)["id"] == emergency
    assert rows |> tl() |> Enum.map(& &1["severity"]) |> Enum.uniq() == ["critical"]
  end

  test "the alert resolved last comes first, and one without an end comes last", %{source: source, now: now} do
    hour_ago = DateTime.shift(now, hour: -1)
    resolved = %{status: "resolved"}

    [no_end] = insert(source, 1, Map.put(resolved, :triggered_at, now))
    [short] = insert(source, 1, Map.merge(resolved, %{triggered_at: hour_ago, resolved_at: hour_ago}))

    [long] =
      insert(source, 1, Map.merge(resolved, %{triggered_at: DateTime.shift(now, day: -10), resolved_at: now}))

    query = "in:alerts status:resolved source_id:#{source}"

    assert ids(read("#{query} sort:resolved_at:desc,triggered_at:desc,id:desc limit:100")) == [long, short, no_end]
    assert ids(read("#{query} sort:resolved_at:asc limit:100")) == [short, long, no_end]
  end

  test "UUIDs with valid UTF-8 bytes round-trip as IDs while identical text stays text", %{source: source, now: now} do
    raw_id = <<"sample", 0x41, 0xC2, 0xA1, "tic-001">>
    raw_event_id = <<"sample", 0x41, 0xC2, 0xA1, "tic-002">>
    id = Ecto.UUID.load!(raw_id)
    event_id = Ecto.UUID.load!(raw_event_id)

    row = %{id: raw_id, event_id: raw_event_id, title: raw_id, source_id: source, triggered_at: now}
    {1, _} = Repo.insert_all("alerts", [row], prefix: "platform")

    assert [%{"id" => ^id, "event_id" => ^event_id, "service_check_id" => nil, "title" => ^raw_id}] =
             read("in:alerts source_id:#{source} id:#{id} event_id:#{event_id}")
  end

  test "alerts resolved in the same second go on by id from page to page", %{source: source, now: now} do
    inserted = insert(source, 150, %{status: "resolved", triggered_at: now, resolved_at: now})

    query =
      "in:alerts status:resolved source_id:#{source} sort:resolved_at:desc,triggered_at:desc,id:desc limit:50"

    {first, cursor} = page(query, nil)
    {second, cursor} = page(query, cursor)
    {third, _cursor} = page(query, cursor)

    assert Enum.map([first, second, third], &length/1) == [50, 50, 50]
    # The exact order matters: without the id tie break, equal rows can also come
    # back once each, in the order Postgres scans them.
    assert first ++ second ++ third == Enum.sort(inserted, :desc)
  end

  defp insert(source, count, fields) do
    ids = for _ <- 1..count, do: Ecto.UUID.generate()

    rows =
      Enum.map(ids, fn id ->
        Map.merge(%{id: Ecto.UUID.dump!(id), title: "Synthetic alert", source_id: source}, fields)
      end)

    {^count, _} = Repo.insert_all("alerts", rows, prefix: "platform")
    ids
  end

  defp read(query) do
    assert {:ok, %{"results" => rows}} = SRQL.query(query, %{scope: @scope})
    rows
  end

  defp page(query, cursor) do
    assert {:ok, %{"results" => rows, "pagination" => pagination}} =
             SRQL.query(query, %{scope: @scope, cursor: cursor})

    {ids(rows), pagination["next_cursor"]}
  end

  defp ids(rows), do: Enum.map(rows, & &1["id"])
end
