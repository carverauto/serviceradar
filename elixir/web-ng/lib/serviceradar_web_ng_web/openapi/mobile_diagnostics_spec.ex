defmodule ServiceRadarWebNGWeb.OpenAPI.MobileDiagnosticsSpec do
  @moduledoc "OpenAPI 3.0 definitions of the mobile apps' diagnostics endpoints. See `MobileSpec`."

  import ServiceRadarWebNGWeb.OpenAPI.MobileSchemas

  alias OpenApiSpex.Operation
  alias OpenApiSpex.PathItem
  alias OpenApiSpex.Schema
  alias ServiceRadarWebNG.Diagnostics.MtrOptions
  alias ServiceRadarWebNG.Diagnostics.MtrRunner

  @spec paths(String.t()) :: map()
  def paths(tag) do
    %{
      "/api/mobile/v1/diagnostics/mtr" => %PathItem{
        post: %Operation{
          operationId: "runMobileMtr",
          summary: "Dispatch an on-demand MTR trace",
          tags: [tag],
          requestBody: body("MobileMtrRunRequest"),
          responses: responses()
        }
      },
      "/api/mobile/v1/diagnostics/mtr/bulk" => %PathItem{
        post: %Operation{
          operationId: "runMobileBulkMtr",
          summary: "Dispatch a bulk MTR job",
          tags: [tag],
          requestBody: body("MobileMtrBulkRunRequest"),
          responses: responses()
        }
      }
    }
  end

  @spec schemas() :: %{String.t() => Schema.t()}
  def schemas do
    %{
      "MobileMtrRunRequest" => %{
        object(%{
          agent_id: string("Agent UID that executes the trace"),
          target: string("Target hostname or IP address"),
          protocol: one_of(MtrOptions.protocols())
        })
        | required: [:agent_id, :target],
          additionalProperties: false
      },
      "MobileMtrBulkRunRequest" => %{
        object(%{
          agent_id: string("Agent UID that executes the bulk job"),
          targets: %Schema{
            type: :array,
            minItems: 1,
            maxItems: MtrRunner.max_manual_targets(),
            items: %Schema{type: :string, minLength: 1}
          },
          target_query: string("SRQL query selecting target devices"),
          protocol: one_of(MtrOptions.protocols()),
          execution_profile: one_of(MtrOptions.execution_profiles()),
          concurrency: %Schema{type: :integer, minimum: 1, maximum: 256},
          selector_limit: %Schema{type: :integer, minimum: 1, maximum: 500},
          tcp_port: %Schema{type: :integer, minimum: 1, maximum: 65_535, description: "Requires protocol tcp."},
          max_hops: %Schema{type: :integer, minimum: 1, maximum: 64}
        })
        | required: [:agent_id],
          additionalProperties: false,
          description: "Provide exactly one of targets or target_query."
      },
      "MobileMtrDispatchResponse" =>
        object(%{
          data: %Schema{type: :object, additionalProperties: true}
        })
    }
  end

  defp responses do
    Map.merge(signed_in_errors(), %{
      202 => json_response("MTR command queued", "MobileMtrDispatchResponse"),
      400 => json_response("A parameter is not valid", "MobileError"),
      403 =>
        json_response(
          "The user may not run MTR traces, or the token's scope does not allow this route",
          "MobileError"
        ),
      409 => json_response("Agent is busy", "MobileError"),
      422 => json_response("Unprocessable request or empty target selection", "MobileError"),
      503 => json_response("Agent is offline", "MobileError")
    })
  end
end
