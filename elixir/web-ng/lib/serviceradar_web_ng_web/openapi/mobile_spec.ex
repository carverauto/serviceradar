defmodule ServiceRadarWebNGWeb.OpenAPI.MobileSpec do
  @moduledoc """
  OpenAPI 3.0 path and schema definitions for the mobile apps' endpoints.

  Merged only into the live `/api/v2/open_api` document, whose paths are absolute.
  Paths in the committed `priv/static/openapi.json` are relative to `/api/v2`, and
  these endpoints are outside it.
  """

  import ServiceRadarWebNGWeb.OpenAPI.MobileSchemas

  alias OpenApiSpex.OpenApi
  alias OpenApiSpex.Operation
  alias OpenApiSpex.PathItem
  alias OpenApiSpex.Schema
  alias OpenApiSpex.Tag
  alias ServiceRadarWebNGWeb.OpenAPI.MobileAlertSpec
  alias ServiceRadarWebNGWeb.OpenAPI.MobileCameraSpec
  alias ServiceRadarWebNGWeb.OpenAPI.MobileDashboardSpec
  alias ServiceRadarWebNGWeb.OpenAPI.MobileDiagnosticsSpec

  @tag_name "mobile"

  @spec merge_spec(OpenApi.t()) :: OpenApi.t()
  def merge_spec(%OpenApi{} = spec) do
    components = %{spec.components | schemas: Map.merge(spec.components.schemas || %{}, schemas())}
    tag = %Tag{name: @tag_name, description: "Endpoints of the ServiceRadar mobile apps"}

    %{spec | paths: Map.merge(spec.paths, paths()), components: components, tags: (spec.tags || []) ++ [tag]}
  end

  @spec paths() :: map()
  def paths do
    @tag_name
    |> MobileDashboardSpec.paths()
    |> Map.merge(MobileAlertSpec.paths(@tag_name))
    |> Map.merge(MobileCameraSpec.paths(@tag_name))
    |> Map.merge(MobileDiagnosticsSpec.paths(@tag_name))
    |> Map.merge(%{
      "/.well-known/serviceradar/mobile" => %PathItem{get: discovery_operation()},
      "/api/mobile/v1/bootstrap" => %PathItem{get: bootstrap_operation()}
    })
  end

  @spec schemas() :: %{String.t() => Schema.t()}
  def schemas do
    MobileDashboardSpec.schemas()
    |> Map.merge(MobileAlertSpec.schemas())
    |> Map.merge(MobileCameraSpec.schemas())
    |> Map.merge(MobileDiagnosticsSpec.schemas())
    |> Map.merge(%{
      "MobileDiscovery" => discovery_schema(),
      "MobileBootstrap" => bootstrap_schema(),
      "MobileError" => %{object(%{error: string(), message: string()}) | required: [:error]}
    })
  end

  defp discovery_operation do
    %Operation{
      operationId: "getMobileDiscovery",
      summary: "Discover a ServiceRadar installation",
      description: "Tells a mobile app whether it can sign in here and where. Needs no authentication.",
      tags: [@tag_name],
      security: [],
      responses: %{
        200 => json_response("Discovery document", "MobileDiscovery"),
        503 => json_response("The sign-in settings could not be read. Try again.", "MobileError")
      }
    }
  end

  defp bootstrap_operation do
    %Operation{
      operationId: "getMobileBootstrap",
      summary: "Get the signed-in user, permissions, features and home dashboard",
      description: "Reachable with an access token that has the `mobile` scope.",
      tags: [@tag_name],
      responses: Map.put(signed_in_errors(), 200, json_response("Start-up data", "MobileBootstrap"))
    }
  end

  defp discovery_schema do
    object(%{
      product: %Schema{type: :string, enum: ["serviceradar"]},
      api_level: api_level(),
      sign_in: object(%{available: %Schema{type: :boolean}, reason: reason("Only `passive_proxy` today.")}),
      oauth:
        object(%{
          client_id: string(),
          scope: string(),
          redirect_uri: string(),
          authorization_path: path("Relative to the installation's origin."),
          token_path: path("Relative to the installation's origin."),
          revocation_path: path("Relative to the installation's origin.")
        })
    })
  end

  defp bootstrap_schema do
    object(%{
      api_level: api_level(),
      user:
        object(%{
          id: %Schema{type: :string, format: :uuid},
          email: string(),
          display_name: %Schema{type: :string, nullable: true},
          role: string(),
          timezone: %Schema{type: :string, description: "IANA time zone name"}
        }),
      permissions: %Schema{type: :array, items: string(), description: "Permission keys the user holds"},
      features: %Schema{
        type: :array,
        items:
          object(%{
            id: string(),
            available: %Schema{type: :boolean},
            reason:
              reason(
                "`permission_required` when the user has no access to it. `starrocks_required` or " <>
                  "`webrtc_disabled` when the user is allowed but the installation does not provide the feature."
              )
          })
      },
      home_dashboard: %{
        object(%{
          type: %Schema{type: :string, enum: ["authored", "package"]},
          id: string(),
          title: string(),
          native: %Schema{
            type: :boolean,
            description: "Whether the apps can draw this package. False for authored dashboards, which they always draw."
          },
          path: path("The dashboard's page in the web UI.")
        })
        | nullable: true,
          description: "Null when the user's homepage is the overview or the dashboards list."
      }
    })
  end

  defp api_level, do: %Schema{type: :integer, minimum: 1, description: "Version of the mobile API"}

  defp reason(codes) do
    %Schema{type: :string, nullable: true, description: "Null when available. New codes may appear. " <> codes}
  end
end
