defmodule ServiceRadarWebNG.Dashboards.LayerDataTest do
  use ExUnit.Case, async: true

  alias ServiceRadarSRQL.Native
  alias ServiceRadarWebNG.Dashboards.LayerData

  @moduletag :db_free

  # The test passes its answer as the scope: a function of the query options.
  defmodule FakeSRQL do
    @moduledoc false
    def query("in:wifi_sites", %{scope: answer} = opts), do: answer.(opts)

    # What the real Arrow path returns for this entity: one column of objects.
    def query_arrow("in:wifi_sites", _opts), do: Native.encode_arrow_json(["result"], ~s([{"result": {}}]))
  end

  @frame %{"id" => "sites", "query" => "in:wifi_sites", "limit" => 3, "encoding" => "arrow_ipc"}
  @points %{"id" => "sites", "type" => "scatterplot", "position" => ["longitude", "latitude"]}

  test "a layer gets its own columns once, with positions, size and sums as numbers" do
    layer =
      Map.merge(@points, %{
        "fill_color_field" => "status",
        "fill_color_map" => %{"up" => "ok"},
        "radius_field" => "ap_count",
        "cluster" => %{"aggregate_fields" => ["down_count"]},
        "sheet" => %{
          "title_field" => "name",
          "fields" => ["status", "metadata.region"],
          "link" => %{"type" => "device", "field" => "device_uid"}
        }
      })

    rows = [
      %{
        "name" => "SITE01",
        "longitude" => "-87.50",
        "latitude" => 41,
        "status" => "up",
        "ap_count" => "12.50",
        "down_count" => 2,
        "metadata" => %{"region" => "north", "note" => "not used"},
        "device_uid" => "device-1",
        "address" => "not used"
      }
    ]

    columns = ~w(longitude latitude ap_count down_count status name metadata.region device_uid)

    expected = [
      %{
        "longitude" => -87.5,
        "latitude" => 41.0,
        "ap_count" => 12.5,
        "down_count" => 2.0,
        "status" => "up",
        "name" => "SITE01",
        "metadata.region" => "north",
        "device_uid" => "device-1"
      }
    ]

    assert load(layer, rows) == {:ok, %{arrow: arrow(columns, expected), truncated: false, unplaced: 0}}
  end

  test "rows without a valid position are left out and counted" do
    bad_ends = [
      %{},
      %{"to_lng" => nil, "to_lat" => 1.5},
      %{"to_lng" => "", "to_lat" => 1.5},
      %{"to_lng" => "12.5 E", "to_lat" => 1.5},
      %{"to_lng" => 180.5, "to_lat" => 1.5},
      %{"to_lng" => 12.5, "to_lat" => "-90.5"}
    ]

    start = %{"lng" => 10.5, "lat" => 20.5}
    placed = Map.merge(start, %{"to_lng" => -180.0, "to_lat" => 90.0})
    rows = Enum.map(bad_ends, &Map.merge(start, &1)) ++ [placed, 7]

    layer = %{"type" => "line", "source_position" => ["lng", "lat"], "target_position" => ["to_lng", "to_lat"]}

    assert load(layer, rows, 10) ==
             {:ok, %{arrow: arrow(~w(lng lat to_lng to_lat), [placed]), truncated: false, unplaced: 7}}
  end

  test "one row over the limit is not delivered but reported" do
    rows = for n <- 1..4, do: %{"longitude" => n + 0.5, "latitude" => 1.5}
    expected = arrow(~w(longitude latitude), Enum.take(rows, 3))

    assert load(@points, Enum.take(rows, 3)) == {:ok, %{arrow: expected, truncated: false, unplaced: 0}}
    assert load(@points, rows) == {:ok, %{arrow: expected, truncated: true, unplaced: 0}}
  end

  test "rows from an interrupted walk are reported as truncated" do
    answer = fn
      %{cursor: "page-2"} ->
        {:error, :connection_lost}

      _opts ->
        {:ok, %{"results" => [%{"longitude" => 1.5, "latitude" => 2.5}], "pagination" => %{"next_cursor" => "page-2"}}}
    end

    assert {:ok, %{truncated: true}} = LayerData.load(@frame, @points, answer, srql_module: FakeSRQL)
  end

  test "a failed query gives the code the app shows" do
    for {answer, code} <- [
          {{:error, :forbidden}, :forbidden},
          {{:error, :starrocks_required}, :starrocks_required},
          {{:error, "syntax error in in:wifi_sites"}, :query_failed},
          {{:ok, %{"error" => "not a list of rows"}}, :query_failed}
        ] do
      assert LayerData.load(@frame, @points, fn _opts -> answer end, srql_module: FakeSRQL) == {:error, code}
    end
  end

  # Answers like a database: never more rows than asked for.
  defp load(layer, rows, limit \\ 3) do
    answer = fn opts -> {:ok, %{"results" => Enum.take(rows, opts.limit)}} end
    LayerData.load(%{@frame | "limit" => limit}, layer, answer, srql_module: FakeSRQL)
  end

  # Without a stated type, so these rows must already hold what a reader finds.
  defp arrow(columns, rows) do
    {:ok, arrow} = Native.encode_arrow_json(columns, Jason.encode!(rows))
    arrow
  end
end
