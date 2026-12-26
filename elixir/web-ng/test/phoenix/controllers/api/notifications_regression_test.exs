defmodule ServiceRadarWebNGWeb.Api.NotificationsRegressionTest do
  use ExUnit.Case, async: true

  import Phoenix.ConnTest, only: [json_response: 2]
  import Plug.Conn, only: [assign: 3, put_req_header: 3]

  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNGWeb.Api.NotificationProviderController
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

    assert outcome.headline == "Outbound URL refused"
  end
end
