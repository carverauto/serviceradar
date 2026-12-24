defmodule ServiceRadarWebNG.Dashboards.FrameRowsTest do
  use ExUnit.Case, async: true

  alias ServiceRadarSRQL.Native
  alias ServiceRadarWebNG.Dashboards.FrameRows

  @moduletag :db_free

  # The test passes its answer as the scope: a function of the query options.
  defmodule FakeSRQL do
    @moduledoc false
    def query("in:" <> _entity, %{scope: answer} = opts), do: answer.(opts)

    # What the real Arrow path returns for this entity: one column of objects.
    def query_arrow("in:wifi_sites", _opts), do: Native.encode_arrow_json(["result"], ~s([{"result": {}}]))
  end

  @frame %{"id" => "sites", "query" => "in:wifi_sites", "limit" => 3, "encoding" => "arrow_ipc"}

  test "one row over the limit is not delivered but reported" do
    rows = for n <- 1..4, do: %{"site_code" => "SITE0#{n}"}
    # Answers like a database: never more rows than asked for.
    load = fn frame, rows -> load(frame, fn opts -> {:ok, %{"results" => Enum.take(rows, opts.limit)}} end) end

    assert {:ok, %{rows: delivered, truncated: false}} = load.(@frame, Enum.take(rows, 3))
    assert delivered == Enum.take(rows, 3)
    assert {:ok, %{rows: ^delivered, truncated: true}} = load.(@frame, rows)

    # A frame without a limit has the default one, which is reported just as well.
    many = List.duplicate(%{"site_code" => "SITE01"}, 501)
    assert {:ok, %{rows: rows, truncated: true}} = load.(Map.delete(@frame, "limit"), many)
    assert length(rows) == 500
  end

  # A provider refuses a query for more than 100 rows, so the frame may not ask for 101.
  test "a provider's frame with the largest limit is asked for as it is" do
    frame = Map.merge(@frame, %{"query" => "in:cases", "limit" => 100})

    page = fn next_cursor ->
      fn %{limit: limit} when limit <= 100 ->
        rows = List.duplicate(%{"title" => "Case"}, limit)
        {:ok, %{"results" => rows, "pagination" => %{"next_cursor" => next_cursor}}}
      end
    end

    assert {:ok, %{rows: rows, truncated: false}} = load(frame, page.(nil))
    assert length(rows) == 100
    assert {:ok, %{rows: ^rows, truncated: true}} = load(frame, page.("page-2"))
  end

  test "a provider's frame with a larger limit asks for no more than 100 rows and reports the rest" do
    frame = @frame |> Map.put("query", "in:cases") |> Map.delete("limit")

    answer = fn
      %{limit: limit} when limit <= 100 ->
        rows = List.duplicate(%{"title" => "Case"}, limit)
        {:ok, %{"results" => rows, "pagination" => %{"next_cursor" => "page-2"}}}

      _opts ->
        {:error, "provider refuses more than 100 rows"}
    end

    assert {:ok, %{rows: rows, truncated: true}} = load(frame, answer)
    assert length(rows) == 100
  end

  # Statistics and fleet queries answer one page and never a cursor.
  test "a frame larger than one page of a query without cursors is reported as truncated" do
    frame = Map.put(@frame, "limit", 10_000)
    answer = fn opts -> {:ok, %{"results" => List.duplicate(%{"n" => 1}, opts.limit)}} end

    assert {:ok, %{rows: rows, truncated: true}} = load(frame, answer)
    assert rows != [] and length(rows) < 10_000

    few = fn _opts -> {:ok, %{"results" => List.duplicate(%{"n" => 1}, 30)}} end
    assert {:ok, %{rows: rows, truncated: false}} = load(frame, few)
    assert length(rows) == 30
  end

  test "rows from an interrupted walk are reported as truncated" do
    answer = fn
      %{cursor: "page-2"} -> {:error, :connection_lost}
      _opts -> {:ok, %{"results" => [%{"n" => 1}], "pagination" => %{"next_cursor" => "page-2"}}}
    end

    assert {:ok, %{rows: [%{"n" => 1}], truncated: true}} = load(@frame, answer)
  end

  test "a failed query gives the code the app shows" do
    for {answer, code} <- [
          {{:error, :forbidden}, :forbidden},
          {{:error, :starrocks_required}, :starrocks_required},
          {{:error, "syntax error in in:wifi_sites"}, :query_failed},
          {{:ok, %{"error" => "not a list of rows"}}, :query_failed}
        ] do
      assert load(@frame, fn _opts -> answer end) == {:error, code}
    end
  end

  defp load(frame, answer), do: FrameRows.load(frame, answer, srql_module: FakeSRQL)
end
