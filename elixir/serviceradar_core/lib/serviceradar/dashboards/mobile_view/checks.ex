defmodule ServiceRadar.Dashboards.MobileView.Checks do
  @moduledoc """
  Checks shared by the parts of a mobile view. Each returns a list of messages that start with
  the path of the value they are about; an empty list means the value is fine.
  """

  @where_field ~r/\A[a-z][a-z0-9_.]{0,63}\z/
  # The words the SRQL parser (rust/srql/src/parser.rs) reads as part of the query itself. As a
  # filter they would change the frame's entity, size, order or time instead.
  @control_words ~w(
    agg bounded bucket context downsample in limit mode order other rollup_stats series sort stats
    time timeframe value_field window
  )
  @max_where 8

  @doc "Runs `check` on each item with the item's path, such as `mobile_view.panels[2]`."
  def each(items, path, check) do
    items
    |> Enum.with_index()
    |> Enum.flat_map(fn {item, index} -> check.(item, "#{path}[#{index}]") end)
  end

  @doc """
  Runs `check` on a list whose size is in the range. A manifest can hold many thousand
  entries, so those of a list that is too long are not looked at.
  """
  def sized(list, min..max//_, path, check) do
    count = length(list)

    if count < min or count > max,
      do: ["#{path} has #{count} entries; #{min} to #{max} are allowed"],
      else: check.(list)
  end

  def allowed_keys(map, allowed, path) do
    for key <- Map.keys(map), key not in allowed, do: "#{path}.#{key} is not supported here"
  end

  def text(map, key, path) do
    if is_binary(map[key]) and map[key] != "",
      do: [],
      else: ["#{path}.#{key} must be a non-empty string"]
  end

  @doc "An optional number; `range` limits it."
  def number(map, key, path, range \\ nil) do
    case Map.fetch(map, key) do
      :error -> []
      {:ok, value} when is_number(value) -> in_range(value, range, "#{path}.#{key}")
      {:ok, _value} -> ["#{path}.#{key} must be a number"]
    end
  end

  defp in_range(value, min..max//_, path) when value < min or value > max,
    do: ["#{path} must be from #{min} to #{max}"]

  defp in_range(_value, _range, _path), do: []

  def boolean(map, key, path) do
    if is_boolean(Map.get(map, key, true)), do: [], else: ["#{path}.#{key} must be true or false"]
  end

  @doc "The frame a panel or layer names; `nil` with a message when the manifest has no such frame."
  def frame(%{"frame" => id}, _path, %{frames: frames}) when is_map_key(frames, id),
    do: {frames[id], []}

  def frame(%{"frame" => id}, path, _context),
    do: {nil, ["#{path}.frame names #{inspect(id)}, which is not in data_frames"]}

  def frame(_holder, path, _context), do: {nil, ["#{path}.frame is required"]}

  @doc "A required field name."
  def field(map, key, path, frame) do
    case text(map, key, path) do
      [] -> known_fields([map[key]], "#{path}.#{key}", frame)
      errors -> errors
    end
  end

  @doc "An optional list of field names."
  def fields(map, key, path, size, frame) do
    path = "#{path}.#{key}"
    names = Map.get(map, key, [])

    if not is_list(names) or not Enum.all?(names, &(is_binary(&1) and &1 != "")) do
      ["#{path} must be a list of field names"]
    else
      sized(names, size, path, &known_fields(&1, path, frame))
    end
  end

  @doc "Refuses names a frame does not return. That is only known when the frame declares its fields."
  def known_fields(names, path, %{"fields" => fields, "id" => id}) do
    for name <- names, name not in fields do
      "#{path} names #{inspect(name)}, which is not a field of frame #{inspect(id)}"
    end
  end

  def known_fields(_names, _path, _frame), do: []

  @doc """
  The optional `where` of a panel or layer. Its keys are SRQL fields of the frame's query, which
  the frame does not have to return, so they are not compared with the frame's `fields`.
  """
  def where(%{"where" => where}, path, context) when is_map(where) do
    if map_size(where) > @max_where,
      do: ["#{path}.where has #{map_size(where)} entries; at most #{@max_where} are allowed"],
      else: Enum.flat_map(where, &filter(&1, "#{path}.where", context.variables))
  end

  def where(%{"where" => _where}, path, _context), do: ["#{path}.where must be an object"]
  def where(_holder, _path, _context), do: []

  defp filter({field, value}, path, variables) do
    path = "#{path}.#{field}"

    cond do
      field in @control_words -> ["#{path} is an SRQL control word, not a field"]
      field =~ @where_field -> filter_value(value, path, variables)
      true -> ["#{path} is not a valid SRQL field name"]
    end
  end

  defp filter_value("$" <> name, path, variables) do
    if is_map_key(variables, name),
      do: [],
      else: ["#{path} names variable #{inspect(name)}, which the view does not declare"]
  end

  defp filter_value(value, _path, _variables)
       when is_binary(value) or is_number(value) or is_boolean(value), do: []

  defp filter_value(_value, path, _variables),
    do: ["#{path} must be a string, number, boolean or variable"]
end
