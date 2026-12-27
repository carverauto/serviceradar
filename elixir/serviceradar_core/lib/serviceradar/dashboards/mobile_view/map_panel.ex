defmodule ServiceRadar.Dashboards.MobileView.MapPanel do
  @moduledoc """
  Checks a mobile view's map panel. Its layers draw the rows of package frames as points, labels,
  lines or arcs. Unlike other panels it accepts no key it does not know, so a misspelled option
  is an error and not a map that looks slightly wrong.
  """

  import ServiceRadar.Dashboards.MobileView.Checks

  @panel_keys ~w(title section visual_type layout display_config visual_config layers fit view)
  @layer_keys ~w(id type frame where min_zoom max_zoom sheet)
  @zoom 0..22
  @radius 1..64
  @max_rows 20_000

  @layer_id ~r/\A[a-z0-9][a-z0-9_-]{0,63}\z/
  @hex_color ~r/\A#[0-9a-fA-F]{6}\z/
  @color_names ~w(ok warning critical unknown brand ink muted)
  @link_types ~w(device alert dashboard)

  @spec validate(map(), String.t(), map()) :: [String.t()]
  def validate(panel, path, context) do
    allowed_keys(panel, @panel_keys, path) ++
      boolean(panel, "fit", path) ++
      view(panel, path) ++
      layers(panel["layers"], "#{path}.layers", context)
  end

  defp view(%{"view" => view}, path) when is_map(view) do
    path = "#{path}.view"
    ranges = %{"longitude" => -180..180, "latitude" => -90..90, "zoom" => @zoom}

    allowed_keys(view, Map.keys(ranges), path) ++
      Enum.flat_map(ranges, fn {key, range} ->
        if is_map_key(view, key),
          do: number(view, key, path, range),
          else: ["#{path}.#{key} is required"]
      end)
  end

  defp view(%{"view" => _view}, path), do: ["#{path}.view must be an object"]
  defp view(_panel, _path), do: []

  defp layers([_ | _] = layers, path, context) do
    sized(layers, 1..6, path, fn layers ->
      repeated_ids(layers, path) ++ each(layers, path, &layer(&1, &2, context))
    end)
  end

  defp layers(_layers, path, _context), do: ["#{path} must be a non-empty list"]

  defp repeated_ids(layers, path) do
    ids = Enum.map(layers, &(is_map(&1) && &1["id"]))

    for {id, index} <- Enum.with_index(ids), id in Enum.take(ids, index), is_binary(id) do
      "#{path}[#{index}].id #{inspect(id)} is already used by another layer"
    end
  end

  defp layer(layer, path, context) when is_map(layer) do
    {frame, frame_errors} = frame(layer, path, context)

    id(layer["id"], path) ++
      frame_errors ++
      row_limit(frame, path) ++
      where(layer, path, context) ++
      number(layer, "min_zoom", path, @zoom) ++
      number(layer, "max_zoom", path, @zoom) ++
      zoom_order(Map.get(layer, "min_zoom", 0), Map.get(layer, "max_zoom", 22), path) ++
      sheet(layer, path, frame) ++
      shape(layer, path, frame)
  end

  defp layer(_layer, path, _context), do: ["#{path} must be an object"]

  defp id(id, path) do
    if is_binary(id) and id =~ @layer_id,
      do: [],
      else: ["#{path}.id must be up to 64 lowercase letters, digits, - or _"]
  end

  # The default frame limit of 500 would silently drop points, so a map frame states its own.
  defp row_limit(%{"limit" => limit}, _path) when limit <= @max_rows, do: []
  defp row_limit(nil, _path), do: []

  defp row_limit(%{"id" => id}, path),
    do: ["#{path}.frame names #{inspect(id)}, which must declare a limit from 1 to #{@max_rows}"]

  defp shape(%{"type" => "scatterplot"} = layer, path, frame) do
    radius_keys =
      if is_map_key(layer, "radius_field"),
        do: ~w(radius_field radius_min radius_max radius_scale radius_sqrt),
        else: ["radius"]

    keys = ["position", "cluster"] ++ radius_keys ++ color_keys(layer, "fill_color")

    allowed_keys(layer, @layer_keys ++ keys, path) ++
      position(layer, "position", path, frame) ++
      color(layer, "fill_color", path, frame) ++
      radius(layer, path, frame) ++
      cluster(layer, path, frame)
  end

  defp shape(%{"type" => "text"} = layer, path, frame) do
    keys = ~w(position text_field size) ++ color_keys(layer, "color")

    allowed_keys(layer, @layer_keys ++ keys, path) ++
      position(layer, "position", path, frame) ++
      field(layer, "text_field", path, frame) ++
      number(layer, "size", path, 8..32) ++
      color(layer, "color", path, frame)
  end

  defp shape(%{"type" => type} = layer, path, frame) when type in ["line", "arc"] do
    keys = ~w(source_position target_position width) ++ color_keys(layer, "color")

    allowed_keys(layer, @layer_keys ++ keys, path) ++
      position(layer, "source_position", path, frame) ++
      position(layer, "target_position", path, frame) ++
      number(layer, "width", path, 1..16) ++
      color(layer, "color", path, frame)
  end

  defp shape(_layer, path, _frame),
    do: ["#{path}.type must be one of: scatterplot, text, line, arc"]

  defp position(layer, key, path, frame) do
    case layer[key] do
      [longitude, latitude]
      when is_binary(longitude) and is_binary(latitude) and longitude != "" and latitude != "" ->
        known_fields([longitude, latitude], "#{path}.#{key}", frame)

      _ ->
        ["#{path}.#{key} must be [longitude field, latitude field]"]
    end
  end

  defp radius(%{"radius_field" => _field} = layer, path, frame) do
    field(layer, "radius_field", path, frame) ++
      number(layer, "radius_min", path, @radius) ++
      number(layer, "radius_max", path, @radius) ++
      radius_scale(layer, path) ++
      boolean(layer, "radius_sqrt", path) ++
      radius_order(Map.get(layer, "radius_min", 5), Map.get(layer, "radius_max", 24), path)
  end

  defp radius(layer, path, _frame), do: number(layer, "radius", path, @radius)

  defp radius_order(min, max, path) when is_number(min) and is_number(max) and min > max,
    do: ["#{path}.radius_min #{min} is above radius_max #{max}"]

  defp radius_order(_min, _max, _path), do: []

  defp radius_scale(%{"radius_scale" => scale}, path) when is_number(scale) and scale < 0,
    do: ["#{path}.radius_scale must be 0 or more"]

  defp radius_scale(layer, path), do: number(layer, "radius_scale", path)

  defp zoom_order(min, max, path) when is_number(min) and is_number(max) and min > max,
    do: ["#{path}.min_zoom #{min} is above max_zoom #{max}"]

  defp zoom_order(_min, _max, _path), do: []

  defp cluster(%{"cluster" => cluster}, path, frame) when is_map(cluster) do
    path = "#{path}.cluster"

    allowed_keys(cluster, ~w(radius_pixels disable_at_zoom aggregate_fields fill_color), path) ++
      number(cluster, "radius_pixels", path, 8..200) ++
      number(cluster, "disable_at_zoom", path, 1..22) ++
      fields(cluster, "aggregate_fields", path, 0..8, frame) ++
      literal(cluster, "fill_color", path)
  end

  defp cluster(%{"cluster" => _cluster}, path, _frame), do: ["#{path}.cluster must be an object"]
  defp cluster(_layer, _path, _frame), do: []

  @doc "Checks a panel or layer's optional `sheet` object against `frame`."
  @spec validate_sheet(map(), String.t(), map() | nil) :: [String.t()]
  def validate_sheet(holder, path, frame), do: sheet(holder, path, frame)

  defp sheet(%{"sheet" => sheet}, path, frame) when is_map(sheet) do
    path = "#{path}.sheet"

    allowed_keys(sheet, ~w(title_field fields link), path) ++
      field(sheet, "title_field", path, frame) ++
      fields(sheet, "fields", path, 0..12, frame) ++
      link(sheet, path, frame)
  end

  defp sheet(%{"sheet" => _sheet}, path, _frame), do: ["#{path}.sheet must be an object"]
  defp sheet(_layer, _path, _frame), do: []

  defp link(%{"link" => link}, path, frame) when is_map(link) do
    path = "#{path}.link"

    type =
      if link["type"] in @link_types,
        do: [],
        else: ["#{path}.type must be one of: #{Enum.join(@link_types, ", ")}"]

    allowed_keys(link, ~w(type field), path) ++ type ++ field(link, "field", path, frame)
  end

  defp link(%{"link" => _link}, path, _frame), do: ["#{path}.link must be an object"]
  defp link(_sheet, _path, _frame), do: []

  # A color is either one literal or a field with a color for each of its values.
  defp color_keys(layer, key) do
    if is_map_key(layer, "#{key}_field"),
      do: ["#{key}_field", "#{key}_map", "default_#{key}"],
      else: [key]
  end

  defp color(layer, key, path, frame) do
    if is_map_key(layer, "#{key}_field") do
      field(layer, "#{key}_field", path, frame) ++
        color_map(layer["#{key}_map"], "#{path}.#{key}_map") ++
        literal(layer, "default_#{key}", path)
    else
      literal(layer, key, path)
    end
  end

  defp color_map(map, path) when is_map(map) and map_size(map) in 1..32,
    do: Enum.flat_map(map, fn {value, _color} -> literal(map, value, path) end)

  defp color_map(_map, path), do: ["#{path} must have 1 to 32 colors"]

  defp literal(map, key, path) do
    if literal?(Map.get(map, key, "brand")),
      do: [],
      else: [
        "#{path}.#{key} must be one of #{Enum.join(@color_names, ", ")}, " <>
          "or light and dark #rrggbb colors"
      ]
  end

  defp literal?(%{"light" => light, "dark" => dark} = color) when map_size(color) == 2,
    do: hex?(light) and hex?(dark)

  defp literal?(color), do: color in @color_names

  defp hex?(color), do: is_binary(color) and color =~ @hex_color
end
