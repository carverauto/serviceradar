defmodule ServiceRadarWebNGWeb.Api.NotificationsRegressionTest do
  use ExUnit.Case, async: true

  import Phoenix.ConnTest, only: [json_response: 2]
  import Plug.Conn, only: [assign: 3, put_req_header: 3]

  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNGWeb.Api.NotificationProviderController
  alias ServiceRadarWebNGWeb.Api.NotificationRouteController
  alias ServiceRadarWebNGWeb.OpenAPI.NotificationsSpec
  alias ServiceRadarWebNGWeb.Settings.NotificationsLive.Access
  alias ServiceRadarWebNGWeb.Settings.NotificationsLive.TestSend

  @moduletag :db_free

  defp authorized_conn(method, path, params, permissions) do
    scope = %Scope{
      user: %{id: Ecto.UUID.generate(), email: "critic@example.com"},
      permissions: MapSet.new(permissions)
    }

    method
    |> Plug.Test.conn(path, params)
    |> put_req_header("accept", "application/json")
    |> assign(:current_scope, scope)
    |> assign(:params, params)
  end

  test "route reorder controller accepts the route_ids key documented in NotificationsSpec" do
    spec_required = get_in(NotificationsSpec.schemas(), ["NotificationRouteReorder", "required"])
    assert "route_ids" in spec_required

    params = %{"route_ids" => [Ecto.UUID.generate(), Ecto.UUID.generate()]}

    conn =
      :post
      |> authorized_conn("/api/admin/notifications/routes/reorder", params, [Access.routes_manage()])
      |> NotificationRouteController.call(:reorder)

    # Reproduces bug: controller expects "ordered_ids" and rejects "route_ids" with 400
    # while NotificationsSpec and notifications_routes_escalations_controller_test.exs send "route_ids".
    refute conn.status == 400
  end

  test "declarative provider upload dry_run rejects literal loopback/link-local hosts even with template paths" do
    for url <- [
          "https://127.0.0.1/{{ config.path }}",
          "https://169.254.169.254/{{ config.path }}",
          "https://[::1]/{{ config.path }}"
        ] do
      doc = %{
        "schema_version" => 1,
        "key" => "ssrf_bypass_probe",
        "display_name" => "SSRF Bypass Probe",
        "capabilities" => ["send", "test"],
        "payload_formats" => ["plain"],
        "routes" => ["control_plane"],
        "config_schema" => %{
          "type" => "object",
          "properties" => %{"path" => %{"type" => "string"}}
        },
        "request" => %{
          "method" => "POST",
          "url" => url,
          "body_format" => "json",
          "body" => %{"text" => "{{ alert.title }}"}
        },
        "success" => %{"status" => [200]},
        "failure" => %{"retryable_status" => [500]}
      }

      params = %{"document" => doc, "dry_run" => true}

      conn =
        :post
        |> authorized_conn(
          "/api/admin/notifications/providers/upload",
          params,
          [Access.providers_manage()]
        )
        |> NotificationProviderController.call(:upload)

      # Reproduces bug: validate_literal_url short-circuits whenever url contains "{{",
      # accepting hardcoded loopback/link-local hosts on upload/dry_run.
      assert conn.status == 422
      assert json_response(conn, 422)["error"] == "invalid_definition"
    end
  end

  test "declarative test-send refuses http://127.0.0.1 even when a required secret is omitted" do
    provider = %{
      provider_key: "gotify",
      provider_type: :declarative,
      payload_formats: [:plain],
      definition_version: 1,
      definition: %{
        "schema_version" => 1,
        "key" => "gotify",
        "display_name" => "Gotify",
        "capabilities" => ["send", "test"],
        "payload_formats" => ["plain"],
        "routes" => ["control_plane"],
        "config_schema" => %{
          "type" => "object",
          "additionalProperties" => false,
          "required" => ["base_url", "app_token"],
          "properties" => %{
            "base_url" => %{"type" => "string", "format" => "uri"},
            "app_token" => %{
              "type" => "string",
              "secretRef" => true,
              "credentialKind" => "api_token"
            }
          }
        },
        "request" => %{
          "method" => "POST",
          "url" => "{{ config.base_url }}/message",
          "headers" => %{"X-Gotify-Key" => "{{ secrets.app_token }}"},
          "body_format" => "json",
          "body" => %{"message" => "{{ alert.title }}"}
        },
        "success" => %{"status" => [200]},
        "failure" => %{"retryable_status" => [500]}
      }
    }

    assert {:error, outcome} =
             TestSend.run(provider, %{"base_url" => "http://127.0.0.1"}, %{})

    # Reproduces bug: validate_declarative_url ignores render_request errors and falls through
    # to Declarative.test, returning "The destination refused the test" (HTTP 200 in controller)
    # instead of a pre-dispatch 422 headline ("Outbound URL refused" or "Configuration is not valid").
    assert outcome.headline in ["Outbound URL refused", "Configuration is not valid"]
  end
end
