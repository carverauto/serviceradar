defmodule ServiceRadarWebNGWeb.Api.NotificationsSpecTest do
  use ExUnit.Case, async: true

  import Plug.Conn

  alias ServiceRadar.Identity.User
  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNGWeb.Api.NotificationsSupport
  alias ServiceRadarWebNGWeb.OpenAPI.AdminSpec
  alias ServiceRadarWebNGWeb.OpenAPI.NotificationsSpec
  alias ServiceRadarWebNGWeb.Router
  alias ServiceRadarWebNGWeb.Settings.NotificationsLive.Access
  alias ServiceRadarWebNGWeb.Settings.NotificationsLive.TestSend

  @moduletag :db_free

  test "AdminSpec documents every /api/admin/notifications router path and method" do
    spec = AdminSpec.document()
    paths = spec["paths"]

    router_pairs =
      Router.__routes__()
      |> Enum.filter(&String.starts_with?(&1.path, "/api/admin/notifications"))
      |> MapSet.new(fn route ->
        openapi_path =
          Regex.replace(~r/:([a-z_]+)/, route.path, "{\\1}")

        {openapi_path, Atom.to_string(route.verb)}
      end)

    spec_pairs =
      NotificationsSpec.paths()
      |> Enum.flat_map(fn {path, methods} ->
        Enum.map(Map.keys(methods), &{path, &1})
      end)
      |> MapSet.new()

    assert MapSet.difference(router_pairs, spec_pairs) == MapSet.new()
    assert MapSet.difference(spec_pairs, router_pairs) == MapSet.new()

    for {path, method} <- spec_pairs do
      operation = get_in(paths, [path, method])
      assert operation["security"] == [%{"bearerAuth" => []}, %{"apiKeyAuth" => []}]
    end
  end

  test "every local reference emitted for notifications operations resolves in the AdminSpec document" do
    spec = AdminSpec.document()

    notification_paths =
      Map.filter(spec["paths"], fn {path, _ops} -> String.starts_with?(path, "/api/admin/notifications") end)

    assert map_size(notification_paths) > 0

    unresolved =
      notification_paths
      |> resolve_refs_transitively(spec, MapSet.new())
      |> Enum.reject(&resolves?(spec, &1))

    assert unresolved == []
  end

  test "NotificationsSupport.authorize enforces authenticated user and RBAC permissions" do
    unauth_conn = Plug.Test.conn(:get, "/api/admin/notifications/channels")
    assert {:error, :unauthorized} = NotificationsSupport.authorize(unauth_conn, Access.channels_view())

    inactive_scope = %Scope{
      user: %User{id: Ecto.UUID.generate(), status: :inactive, role: :admin},
      permissions: MapSet.new([Access.channels_view()])
    }

    inactive_conn = assign(unauth_conn, :current_scope, inactive_scope)
    assert {:error, :unauthorized} = NotificationsSupport.authorize(inactive_conn, Access.channels_view())

    denied_scope = %Scope{
      user: %{id: Ecto.UUID.generate(), email: "viewer@example.com"},
      permissions: MapSet.new([Access.channels_view()])
    }

    denied_conn = assign(unauth_conn, :current_scope, denied_scope)
    assert {:error, :forbidden} = NotificationsSupport.authorize(denied_conn, Access.channels_manage())
    assert {:ok, ^denied_scope} = NotificationsSupport.authorize(denied_conn, Access.channels_view())
  end

  test "TestSend enforces SSRF policy and scrubs secrets for declarative providers without DB" do
    provider = %{
      provider_key: "custom_webhook",
      provider_type: :declarative,
      payload_formats: [:markdown, :plain],
      definition_version: 2,
      definition: %{
        "schema_version" => 1,
        "key" => "custom_webhook",
        "display_name" => "Custom Webhook",
        "capabilities" => ["send", "test"],
        "payload_formats" => ["markdown", "plain"],
        "routes" => ["control_plane"],
        "config_schema" => %{
          "type" => "object",
          "additionalProperties" => false,
          "required" => ["target_url", "api_token"],
          "properties" => %{
            "target_url" => %{"type" => "string"},
            "api_token" => %{
              "type" => "string",
              "secretRef" => true,
              "credentialKind" => "api_token"
            }
          }
        },
        "request" => %{
          "method" => "POST",
          "url" => "{{ config.target_url }}",
          "headers" => %{"x-api-token" => "{{ secrets.api_token }}"},
          "body_format" => "json",
          "body" => %{"text" => "{{ alert.title }}"}
        },
        "success" => %{"status" => [200, 202]},
        "failure" => %{"retryable_status" => [429, "500-599"]}
      }
    }

    ssrf_result =
      TestSend.run(
        provider,
        %{"target_url" => "https://127.0.0.1/notify"},
        %{"api_token" => "top-secret-token"},
        url_policy: [allow_http?: false]
      )

    assert {:error, %{status: :error, headline: "Outbound URL refused", detail: detail}} = ssrf_result
    assert detail =~ "request.url:"
    refute detail =~ "top-secret-token"
  end

  test "NotificationsSpec schemas reflect controller payloads accurately" do
    schemas = NotificationsSpec.schemas()

    refute Map.has_key?(schemas["NotificationChannelUpsert"]["properties"], "enabled")
    assert Map.has_key?(schemas["NotificationChannelUpsert"]["properties"], "secrets")
    assert Map.has_key?(schemas["NotificationChannelTestSendResult"]["properties"], "redaction_policy")
    assert Map.has_key?(schemas["NotificationProviderVersionsResponse"]["properties"], "versions")
    assert Map.has_key?(schemas["NotificationRoute"]["properties"], "continue")
    assert Map.has_key?(schemas["NotificationEscalationPolicy"]["properties"], "repeat_count")
  end

  defp resolve_refs_transitively(node, spec, seen) do
    node
    |> collect_refs()
    |> Enum.reduce(seen, fn ref, acc ->
      if MapSet.member?(acc, ref) do
        acc
      else
        acc = MapSet.put(acc, ref)

        case pointer_target(spec, ref) do
          {:ok, target} -> resolve_refs_transitively(target, spec, acc)
          :error -> acc
        end
      end
    end)
  end

  defp collect_refs(%{"$ref" => ref} = map) when is_binary(ref) do
    [ref | map |> Map.delete("$ref") |> collect_refs()]
  end

  defp collect_refs(map) when is_map(map), do: map |> Map.values() |> Enum.flat_map(&collect_refs/1)
  defp collect_refs(list) when is_list(list), do: Enum.flat_map(list, &collect_refs/1)
  defp collect_refs(_other), do: []

  defp resolves?(spec, ref), do: match?({:ok, _}, pointer_target(spec, ref))

  defp pointer_target(spec, "#/" <> pointer) do
    pointer
    |> String.split("/")
    |> Enum.reduce_while({:ok, spec}, fn segment, {:ok, node} ->
      case node do
        %{^segment => child} -> {:cont, {:ok, child}}
        _other -> {:halt, :error}
      end
    end)
  end

  defp pointer_target(_spec, _ref), do: :error
end
