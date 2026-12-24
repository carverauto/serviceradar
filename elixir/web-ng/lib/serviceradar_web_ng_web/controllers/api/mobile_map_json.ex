defmodule ServiceRadarWebNGWeb.Api.MobileMapJSON do
  @moduledoc """
  A map panel of a mobile view as the apps draw it: the stored layers with every
  default filled in, and without the frames and filters, which stay on the server.
  """

  @scatterplot %{"radius" => 5}
  @radius_field %{"radius_min" => 5, "radius_max" => 24, "radius_scale" => 1, "radius_sqrt" => true}
  @cluster %{"radius_pixels" => 50, "disable_at_zoom" => 7, "aggregate_fields" => [], "fill_color" => "brand"}
  @text %{"size" => 12}
  @line %{"width" => 2}

  @doc "The data of a stored map panel."
  @spec data(map()) :: map()
  def data(panel) do
    %{
      kind: "map",
      fit: Map.get(panel, "fit", true),
      view: panel["view"],
      layers: Enum.map(panel["layers"], &layer/1)
    }
  end

  defp layer(stored) do
    layer = stored |> Map.drop(["frame", "where"]) |> shape()
    if layer["sheet"], do: Map.update!(layer, "sheet", &Map.put_new(&1, "fields", [])), else: layer
  end

  defp shape(%{"type" => "scatterplot"} = layer) do
    radius = if layer["radius_field"], do: @radius_field, else: @scatterplot
    layer = radius |> Map.merge(layer) |> color("fill_color", "brand")
    if layer["cluster"], do: Map.update!(layer, "cluster", &Map.merge(@cluster, &1)), else: layer
  end

  defp shape(%{"type" => "text"} = layer), do: @text |> Map.merge(layer) |> color("color", "ink")
  defp shape(layer), do: @line |> Map.merge(layer) |> color("color", "brand")

  defp color(layer, key, default) do
    if layer[key <> "_field"],
      do: Map.put_new(layer, "default_" <> key, "unknown"),
      else: Map.put_new(layer, key, default)
  end
end
