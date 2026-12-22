defmodule ServiceRadarWebNGWeb.ControlPlaneAddonUpdatePolicyTest do
  use ExUnit.Case, async: false

  import Plug.Conn
  import Plug.Test

  alias ServiceRadarWebNGWeb.ControlPlaneRuntimeRouter

  @moduletag :db_free

  @runtime_token "test-control-plane-runtime-token-with-more-than-32-bytes"
  @media_token "synthetic-media-installation-token-with-more-than-32-bytes"
  @deployment_ref "ce032564-a123-4bc5-89ab-000000000009"
  @authorization_header "x-serviceradar-control-plane-authorization"

  setup do
    prev_runtime = Application.get_env(:serviceradar_web_ng, :control_plane_runtime)
    prev_media = Application.get_env(:serviceradar_web_ng, :control_plane_media_runtime)

    Application.put_env(:serviceradar_web_ng, :control_plane_runtime, token: @runtime_token)

    Application.put_env(:serviceradar_web_ng, :control_plane_media_runtime,
      token: @media_token,
      deployment_ref: @deployment_ref,
      generation: 1
    )

    on_exit(fn ->
      restore_env(:control_plane_runtime, prev_runtime)
      restore_env(:control_plane_media_runtime, prev_media)
    end)

    :ok
  end

  defp restore_env(key, nil), do: Application.delete_env(:serviceradar_web_ng, key)
  defp restore_env(key, val), do: Application.put_env(:serviceradar_web_ng, key, val)

  defp call_router(method, path, body \\ nil, headers \\ []) do
    conn =
      case body do
        nil -> conn(method, path)
        payload when is_binary(payload) -> conn(method, path, payload)
        payload when is_map(payload) -> conn(method, path, Jason.encode!(payload))
      end

    conn =
      if body == nil do
        conn
      else
        put_req_header(conn, "content-type", "application/json")
      end

    conn =
      Enum.reduce(headers, conn, fn {k, v}, acc ->
        put_req_header(acc, k, v)
      end)

    ControlPlaneRuntimeRouter.call(conn, ControlPlaneRuntimeRouter.init([]))
  end

  defp auth_headers(token \\ @runtime_token) do
    [{@authorization_header, "Bearer " <> token}]
  end

  test "rejects unauthenticated and non-account tokens" do
    assert call_router(:get, "/v1/addons/example-addon/update-policy").status == 401

    assert call_router(
             :put,
             "/v1/addons/example-addon/update-policy",
             %{"update_policy" => "manual_pin"},
             auth_headers(@media_token)
           ).status == 401
  end

  test "PUT rejects bodies outside the update_policy contract before touching storage" do
    put = &call_router(:put, "/v1/addons/example-addon/update-policy", &1, auth_headers())

    for policy <- ["latest", "MANUAL_PIN", true, nil, 1] do
      conn = put.(%{"update_policy" => policy})
      assert conn.status == 422

      assert %{"status" => "validation_error", "reason" => "invalid_update_policy"} =
               Jason.decode!(conn.resp_body)
    end

    for body <- [
          %{"update_policy" => "manual_pin", "explicit_version_pin" => true},
          %{"update_policy" => "manual_pin", "extra" => 1},
          %{"explicit_version_pin" => true},
          %{}
        ] do
      conn = put.(body)
      assert conn.status == 400
      assert %{"status" => "invalid_request"} = Jason.decode!(conn.resp_body)
    end

    assert put.("[]").status == 400
  end

  test "rejects malformed add-on ids and unknown add-on routes" do
    assert call_router(
             :put,
             "/v1/addons/BAD_ID!/update-policy",
             %{"update_policy" => "manual_pin"},
             auth_headers()
           ).status == 400

    assert call_router(:get, "/v1/addons/BAD_ID!/update-policy", nil, auth_headers()).status ==
             400

    assert call_router(:get, "/v1/addons/example-addon/other", nil, auth_headers()).status == 404
  end
end
