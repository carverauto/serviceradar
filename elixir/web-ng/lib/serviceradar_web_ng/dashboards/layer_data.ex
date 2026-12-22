defmodule ServiceRadarWebNG.Dashboards.LayerData do
  @moduledoc """
  The rows of one map layer of a mobile view, as an Arrow file.

  The frame runs through the JSON path of `FrameRunner` even when the web version
  asks for Arrow: only that path unwraps, projects and pages the rows.
  """

  alias ServiceRadarSRQL.Native
  alias ServiceRadarWebNG.Dashboards.FrameRunner

  @error_codes %{
    "forbidden" => :forbidden,
    "starrocks_required" => :starrocks_required,
    "query_failed" => :query_failed
  }

  @doc """
  Runs `frame`, whose query already has its filters, for the stored `layer`.

  `truncated` says that the frame has more rows than its limit, or that not all
  of them could be read. `unplaced` counts the rows left out because they have no
  valid position. `opts` are those of `FrameRunner.run/3`.
  """
  @spec load(map(), map(), term(), keyword()) ::
          {:ok, %{arrow: binary(), truncated: boolean(), unplaced: non_neg_integer()}}
          | {:error, :forbidden | :starrocks_required | :query_failed}
  def load(%{"limit" => limit} = frame, layer, scope, opts \\ []) when is_integer(limit) do
    # One row more than the limit shows whether rows are missing.
    frame = Map.merge(frame, %{"encoding" => "json_rows", "limit" => limit + 1})

    case FrameRunner.run([frame], scope, opts) do
      [%{"status" => "error", "error_code" => code}] ->
        {:error, Map.fetch!(@error_codes, code)}

      # The answer was not a list of rows.
      [%{"raw" => _response}] ->
        {:error, :query_failed}

      [%{"results" => rows} = result] ->
        encode(Enum.take(rows, limit), layer, length(rows) > limit or result["truncated"] == true)
    end
  end

  defp encode(rows, layer, truncated) do
    positions = positions(layer)
    numbers = Enum.flat_map(positions, &Tuple.to_list/1) ++ measures(layer)
    columns = Enum.uniq(numbers ++ other_fields(layer))

    placed =
      rows
      |> Enum.map(fn row -> Map.new(columns, &{&1, value(row, &1)}) end)
      |> Enum.filter(&placed?(&1, positions))

    case Native.encode_arrow_json(columns, Jason.encode!(placed), numbers) do
      {:ok, arrow} -> {:ok, %{arrow: arrow, truncated: truncated, unplaced: length(rows) - length(placed)}}
      {:error, _reason} -> {:error, :query_failed}
    end
  end

  defp positions(layer) do
    for key <- ~w(position source_position target_position), [lng, lat] <- [layer[key]], do: {lng, lat}
  end

  defp measures(layer) do
    List.wrap(layer["radius_field"]) ++ List.wrap(get_in(layer, ["cluster", "aggregate_fields"]))
  end

  defp other_fields(layer) do
    sheet = layer["sheet"] || %{}

    Enum.reject(
      [layer["fill_color_field"], layer["color_field"], layer["text_field"], sheet["title_field"]] ++
        List.wrap(sheet["fields"]) ++ [get_in(sheet, ["link", "field"])],
      &is_nil/1
    )
  end

  # A frame field such as "metadata.site" stays nested in the row.
  defp value(row, field) when is_map(row) do
    case row do
      %{^field => value} ->
        value

      _ ->
        field
        |> String.split(".")
        |> Enum.reduce(row, fn key, parent -> if is_map(parent), do: Map.get(parent, key) end)
    end
  end

  defp value(_row, _field), do: nil

  defp placed?(row, positions) do
    Enum.all?(positions, fn {lng, lat} -> coordinate?(row[lng], 180) and coordinate?(row[lat], 90) end)
  end

  defp coordinate?(value, max) when is_number(value), do: abs(value) <= max

  defp coordinate?(value, max) when is_binary(value) do
    case Float.parse(String.trim(value)) do
      {number, ""} -> abs(number) <= max
      _ -> false
    end
  end

  defp coordinate?(_value, _max), do: false
end
