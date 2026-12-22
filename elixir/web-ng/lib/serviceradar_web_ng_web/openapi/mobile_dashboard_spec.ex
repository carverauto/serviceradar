defmodule ServiceRadarWebNGWeb.OpenAPI.MobileDashboardSpec do
  @moduledoc "OpenAPI 3.0 definitions of the mobile apps' dashboard endpoints. See `MobileSpec`."

  import ServiceRadarWebNGWeb.OpenAPI.MobileSchemas

  alias OpenApiSpex.Header
  alias OpenApiSpex.MediaType
  alias OpenApiSpex.Operation
  alias OpenApiSpex.Parameter
  alias OpenApiSpex.PathItem
  alias OpenApiSpex.RequestBody
  alias OpenApiSpex.Response
  alias OpenApiSpex.Schema
  alias ServiceRadarWebNG.Dashboards.QueryTokens
  alias ServiceRadarWebNGWeb.OpenAPI.MobileMapSchema

  @severities ~w(ok warning critical unknown)

  @spec paths(String.t()) :: map()
  def paths(tag) do
    %{
      "/api/mobile/v1/dashboards" => %PathItem{
        get:
          operation(
            tag,
            "getMobileDashboards",
            "List one folder of the dashboard catalog",
            {"The folder's contents", "MobileDashboardLevel"},
            parameters: [
              query(:folder, uuid(), "The folder to list. The root when absent."),
              page_parameter()
            ]
          )
      },
      "/api/mobile/v1/dashboards/search" => %PathItem{
        get:
          operation(
            tag,
            "searchMobileDashboards",
            "Search folders and dashboards",
            {"The matches", "MobileDashboardSearch"},
            parameters: [query(:q, string(), "The text to search for. No text matches nothing."), page_parameter()]
          )
      },
      "/api/mobile/v1/dashboards/favorite" => %PathItem{
        post:
          operation(
            tag,
            "setMobileDashboardFavorite",
            "Add a dashboard to the user's favorites, or remove it",
            {"The new state", "MobileDashboardFavorite"},
            requestBody: body("MobileDashboardFavoriteRequest")
          )
      },
      "/api/mobile/v1/dashboards/authored/{id}" => %PathItem{
        get:
          operation(
            tag,
            "getMobileDashboard",
            "Get an authored dashboard without the data of its panels",
            {"The dashboard", "MobileDashboard"},
            parameters: [
              path_parameter(:id, "The dashboard's id"),
              query(:folder, uuid(), "The folder to open a template at. Ignored for other dashboards.")
            ]
          )
      },
      "/api/mobile/v1/dashboards/authored/{id}/panels/{panel_id}/data" => %PathItem{
        post:
          operation(
            tag,
            "getMobileDashboardPanelData",
            "Run the query of one panel",
            {"The panel's data, or why its query failed", "MobileDashboardPanel"},
            parameters: [path_parameter(:id, "The dashboard's id"), panel_parameter()],
            requestBody: body("MobileDashboardPanelRequest")
          )
      },
      "/api/mobile/v1/dashboards/package/{slug}" => %PathItem{
        get:
          operation(
            tag,
            "getMobilePackageDashboard",
            "Get a package dashboard that has a mobile view, without the data of its panels",
            {"The dashboard", "MobilePackageDashboard"},
            parameters: [slug_parameter()]
          )
      },
      "/api/mobile/v1/dashboards/package/{slug}/panels/{panel_id}/data" => %PathItem{
        post:
          operation(
            tag,
            "getMobilePackageDashboardPanelData",
            "Run the query of one panel, or get the layers of a map panel",
            {"The panel's data, or why its query failed", "MobileDashboardPanel"},
            parameters: [slug_parameter(), panel_parameter()],
            requestBody: body("MobileDashboardPanelRequest")
          )
      },
      "/api/mobile/v1/dashboards/package/{slug}/panels/{panel_id}/layers/{layer_id}/data" => %PathItem{
        post: layer_operation(tag)
      }
    }
  end

  @spec schemas() :: %{String.t() => Schema.t()}
  def schemas do
    %{
      "MobileDashboardLevel" =>
        object(%{
          folder: nullable(folder(), "Null at the root"),
          breadcrumbs: array(folder()),
          folders: array(folder_entry()),
          dashboards: array(entry()),
          templates: array(entry()),
          favorites: array(entry()),
          next_page: next_page()
        }),
      "MobileDashboardSearch" =>
        object(%{folders: array(folder_entry()), dashboards: array(entry()), next_page: next_page()}),
      "MobileDashboardFavorite" => object(%{favorite: boolean()}),
      "MobileDashboardFavoriteRequest" =>
        object(%{type: one_of(~w(authored package)), id: string(), favorite: boolean()}),
      "MobileDashboard" => object(definition()),
      "MobilePackageDashboard" => object(package_definition()),
      "MobileDashboardPanelRequest" => panel_request(),
      "MobileDashboardPanel" => panel_answer(),
      "MobileMapLayerError" => object(%{error: query_error()})
    }
  end

  defp operation(tag, id, summary, {description, schema}, fields) do
    responses =
      Map.merge(signed_in_errors(), %{
        200 => json_response(description, schema),
        400 => json_response("A parameter is not valid", "MobileError"),
        404 => json_response("It does not exist, or the user may not see it", "MobileError"),
        503 => json_response("The server could not read its data. Try again.", "MobileError")
      })

    struct!(%Operation{operationId: id, summary: summary, tags: [tag], responses: responses}, fields)
  end

  defp layer_operation(tag) do
    operation =
      operation(
        tag,
        "getMobilePackageDashboardLayerData",
        "Run the query of one map layer",
        {"The layer's rows", "MobileMapLayerError"},
        parameters: [slug_parameter(), panel_parameter(), path_parameter(:layer_id, "The layer's id")],
        requestBody: body("MobileDashboardPanelRequest")
      )

    arrow = %Response{
      description: "The layer's rows as an Arrow IPC file with the columns the layer uses",
      headers: %{
        "x-serviceradar-truncated" => %Header{schema: boolean(), description: "Whether there are more rows"},
        "x-serviceradar-unplaced" => %Header{
          schema: %Schema{type: :integer, minimum: 0},
          description: "Rows left out because they have no valid position"
        }
      },
      content: %{"application/vnd.apache.arrow.file" => %MediaType{schema: %Schema{type: :string, format: :binary}}}
    }

    forbidden = %Response{
      description: "The user may not run the layer's query, or the token's scope does not allow this route",
      content: %{
        "application/json" => %MediaType{
          schema: %Schema{oneOf: [reference("MobileMapLayerError"), reference("MobileError")]}
        }
      }
    }

    responses =
      Map.merge(operation.responses, %{
        200 => arrow,
        403 => forbidden,
        409 => json_response("The query needs StarRocks", "MobileMapLayerError"),
        502 => json_response("The query failed", "MobileMapLayerError")
      })

    %{operation | responses: responses}
  end

  defp slug_parameter, do: path_parameter(:slug, "The dashboard's route slug")
  defp panel_parameter, do: path_parameter(:panel_id, "The panel's id")

  defp query(name, schema, description) do
    %Parameter{name: name, in: :query, schema: schema, description: description}
  end

  defp page_parameter, do: query(:page, %Schema{type: :integer, minimum: 0}, "From 0")

  defp path_parameter(name, description) do
    %Parameter{name: name, in: :path, required: true, schema: string(), description: description}
  end

  defp body(schema) do
    %RequestBody{required: true, content: %{"application/json" => %MediaType{schema: reference(schema)}}}
  end

  defp folder, do: object(%{id: uuid(), title: string()})
  defp folder_entry, do: object(%{id: uuid(), title: string(), path: array(folder())})
  defp next_page, do: nullable(%Schema{type: :integer, minimum: 1}, "Null on the last page")

  defp entry do
    object(%{
      type: one_of(~w(authored package)),
      id: string("The route slug of a package"),
      title: string(),
      description: nullable(string()),
      favorite: boolean(),
      template: boolean(),
      native: %Schema{
        type: :boolean,
        description: "Whether the apps can draw this package. False for authored dashboards, which they always draw."
      },
      folder_id: nullable(uuid(), "For a template listed at a folder: the folder to open it at"),
      path: array(folder()),
      web_path: path("The dashboard's page in the web UI")
    })
  end

  defp package_definition do
    basemap = object(%{light_url: string(), dark_url: string(), attribution: string()})

    Map.merge(definition(), %{
      id: string("The dashboard's route slug"),
      basemap:
        nullable(
          basemap,
          "Raster tiles of 256 pixels, as addresses with {z}, {x} and {y}. Both are always set, and the same " <>
            "when there is no source for dark mode. Null: no source is configured, so draw the map without tiles."
        )
    })
  end

  defp definition do
    %{
      id: uuid(),
      title: string(),
      description: nullable(string()),
      favorite: boolean(),
      template: boolean(),
      web_path: path("The dashboard's page in the web UI"),
      folder:
        nullable(object(%{id: uuid(), path: array(folder())}), "The folder it renders in, when the user may list it"),
      variables:
        array(
          object(%{
            name: string(),
            label: string(),
            type: one_of(~w(string integer number boolean)),
            options: array(string()),
            default: string()
          })
        ),
      panels:
        array(
          object(%{
            id: uuid(),
            title: string(),
            type: string("New types may appear"),
            layout:
              object(%{
                x: %Schema{type: :integer, minimum: 0, maximum: 11},
                y: %Schema{type: :integer, minimum: 0},
                w: %Schema{type: :integer, minimum: 1, maximum: 12},
                h: %Schema{type: :integer, minimum: 1}
              }),
            refresh_seconds: %Schema{type: :integer, minimum: 0, description: "0: no automatic refresh"}
          })
        )
    }
  end

  defp panel_request do
    %{
      object(%{
        folder: nullable(uuid(), "The folder a template is opened at"),
        variables: %Schema{type: :object, additionalProperties: string(), description: "Values by variable name"},
        time: nullable(one_of(QueryTokens.time_ranges() ++ [nil]), "Replaces the time range of the query")
      })
      | required: []
    }
  end

  defp panel_answer do
    object(%{
      panel_id: uuid(),
      type: string(),
      generated_at: instant(),
      data: %Schema{
        nullable: true,
        description: "Null when the query failed. New kinds may appear.",
        oneOf: [
          value(),
          gauge(),
          availability(),
          series(),
          categories(),
          status_list(),
          table(),
          pivot(),
          MobileMapSchema.data()
        ]
      },
      error: nullable(query_error())
    })
  end

  defp query_error do
    object(%{code: one_of(~w(forbidden starrocks_required query_failed)), message: string()})
  end

  defp value do
    data("value", %{
      value: nullable(number()),
      text: string(),
      unit: nullable(string()),
      label: nullable(string()),
      severity: severity(),
      trend: nullable(array(point()))
    })
  end

  defp gauge do
    data("gauge", %{
      value: nullable(number()),
      min: number(),
      max: number(),
      text: string(),
      unit: nullable(string()),
      label: nullable(string()),
      severity: severity(),
      trend: nullable(array(point()))
    })
  end

  defp availability do
    data("availability", %{
      ratio: nullable(%Schema{type: :number, minimum: 0, maximum: 1}),
      available: nullable(number()),
      total: nullable(number()),
      text: string(),
      label: nullable(string()),
      severity: severity(),
      trend: nullable(array(point()))
    })
  end

  defp series do
    data("series", %{
      style: one_of(~w(line area)),
      unit: nullable(string()),
      series: array(object(%{name: string(), points: array(point())})),
      truncated: boolean()
    })
  end

  defp categories do
    data("categories", %{
      unit: nullable(string()),
      items: array(object(%{label: string(), value: nullable(number()), text: string(), severity: severity()})),
      truncated: boolean()
    })
  end

  defp status_list do
    data("status_list", %{
      items: array(object(%{label: string(), status: severity(), status_text: string(), detail: nullable(string())})),
      truncated: boolean()
    })
  end

  defp table do
    data("table", %{
      columns:
        array(object(%{key: string(), label: string(), type: one_of(~w(string number boolean datetime object array))})),
      rows: array(array(cell())),
      truncated: boolean()
    })
  end

  defp pivot do
    data("pivot", %{
      row_label: string(),
      columns: array(string()),
      rows: array(object(%{label: string(), cells: array(cell())})),
      truncated: boolean()
    })
  end

  defp data(kind, properties), do: properties |> Map.put(:kind, one_of([kind])) |> object()

  defp severity, do: nullable(one_of(@severities ++ [nil]))
  defp instant, do: %Schema{type: :string, format: :"date-time"}
  defp cell, do: %Schema{nullable: true, description: "A string, number, boolean or null"}

  defp point do
    %Schema{
      type: :array,
      minItems: 2,
      maxItems: 2,
      items: %Schema{nullable: true, description: "An ISO-8601 UTC time, then a number or null"}
    }
  end
end
