defmodule ServiceRadarWebNGWeb.OpenAPI.MobileMapSchema do
  @moduledoc "OpenAPI definition of the data of a map panel. See `MobileDashboardSpec`."

  import ServiceRadarWebNGWeb.OpenAPI.MobileSchemas

  alias OpenApiSpex.Schema

  @color_names ~w(ok warning critical unknown brand ink muted)

  @spec data() :: Schema.t()
  def data do
    object(%{
      kind: one_of(["map"]),
      fit: %Schema{type: :boolean, description: "Whether the map starts by showing all of its rows"},
      view: nullable(object(%{longitude: number(), latitude: number(), zoom: number()}), "Where it starts otherwise"),
      layers: array(layer())
    })
  end

  defp layer do
    required = %{id: string(), type: one_of(~w(scatterplot text line arc))}

    optional = %{
      min_zoom: number(),
      max_zoom: number(),
      sheet: sheet(),
      position: position("Of points and labels"),
      source_position: position("Of lines and arcs"),
      target_position: position("Of lines and arcs"),
      radius: number(),
      radius_field: string("With it, the radius is sqrt(value) * radius_scale from radius_min to radius_max"),
      radius_min: number(),
      radius_max: number(),
      radius_scale: number(),
      radius_sqrt: %Schema{type: :boolean, description: "False: the value itself and not its square root"},
      fill_color: color(),
      fill_color_field: string("A field whose value picks the color from fill_color_map"),
      fill_color_map: color_map(),
      default_fill_color: color(),
      cluster: cluster(),
      text_field: string(),
      size: number(),
      width: number(),
      color: color(),
      color_field: string("A field whose value picks the color from color_map"),
      color_map: color_map(),
      default_color: color()
    }

    %{
      optional(required, optional)
      | description: "The keys depend on the type. All field names are columns of the layer's Arrow file."
    }
  end

  defp sheet do
    link = object(%{type: one_of(~w(device alert dashboard)), field: string()})
    optional(%{fields: array(string())}, %{title_field: string(), link: link})
  end

  defp cluster do
    object(%{
      radius_pixels: number(),
      disable_at_zoom: number(),
      aggregate_fields: array(string()),
      fill_color: color()
    })
  end

  defp position(description) do
    %Schema{
      type: :array,
      items: string(),
      minItems: 2,
      maxItems: 2,
      description: description <> ": the longitude field, then the latitude field"
    }
  end

  defp color do
    %Schema{oneOf: [one_of(@color_names), object(%{light: string("#rrggbb"), dark: string("#rrggbb")})]}
  end

  defp color_map, do: %Schema{type: :object, additionalProperties: color()}

  defp optional(required, optional) do
    %{object(required) | properties: Map.merge(optional, required)}
  end
end
