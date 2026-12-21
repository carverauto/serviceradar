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

  defmodule FakeAddonPolicy do
    @moduledoc false
    use Agent

    def start_link(_opts) do
      Agent.start_link(
        fn ->
          %{
            policy: "track_latest_approved",
            explicit_version_pin: false,
            last_call: nil
          }
        end,
        name: __MODULE__
      )
    end

    def get_policy(addon_id, _opts) do
      state = Agent.get(__MODULE__, & &1)

      {:ok,
       %{
         addon_id: addon_id,
         assignments: [
           %{
             id: "11111111-1111-4111-8111-111111111111",
             agent_uid: "agent-1",
             addon_package_id: "22222222-2222-4222-8222-222222222222",
             enabled: true,
             update_policy: state.policy,
             explicit_version_pin: state.explicit_version_pin
           }
         ],
         profiles: [],
         active_auto_rollouts: 0
       }}
    end

    def apply_policy(addon_id, attrs, _opts) do
      case {Map.get(attrs, "update_policy"), Map.get(attrs, "explicit_version_pin")} do
        {"manual_pin", pin} when pin in [nil, true] ->
          Agent.update(__MODULE__, fn _ ->
            %{
              policy: "manual_pin",
              explicit_version_pin: true,
              last_call: {addon_id, attrs}
            }
          end)

          {:ok,
           %{
             addon_id: addon_id,
             update_policy: "manual_pin",
             explicit_version_pin: true,
             assignments_updated: 1,
             profiles_updated: 0,
             rollouts_canceled: 1
           }}

        {"track_latest_approved", pin} when pin in [nil, false] ->
          Agent.update(__MODULE__, fn _ ->
            %{
              policy: "track_latest_approved",
              explicit_version_pin: false,
              last_call: {addon_id, attrs}
            }
          end)

          {:ok,
           %{
             addon_id: addon_id,
             update_policy: "track_latest_approved",
             explicit_version_pin: false,
             assignments_updated: 1,
             profiles_updated: 0,
             rollouts_canceled: 0
           }}

        {"manual_pin", false} ->
          {:error, :invalid_explicit_version_pin}

        {"track_latest_approved", true} ->
          {:error, :invalid_explicit_version_pin}

        _ ->
          {:error, :invalid_update_policy}
      end
    end
  end

  setup do
    start_supervised!(FakeAddonPolicy)

    prev_runtime = Application.get_env(:serviceradar_web_ng, :control_plane_runtime)
    prev_media = Application.get_env(:serviceradar_web_ng, :control_plane_media_runtime)
    prev_mod = Application.get_env(:serviceradar_web_ng, :control_plane_addon_update_policy_module)

    Application.put_env(:serviceradar_web_ng, :control_plane_runtime, token: @runtime_token)

    Application.put_env(:serviceradar_web_ng, :control_plane_media_runtime,
      token: @media_token,
      deployment_ref: @deployment_ref,
      generation: 1
    )

    Application.put_env(
      :serviceradar_web_ng,
      :control_plane_addon_update_policy_module,
      FakeAddonPolicy
    )

    on_exit(fn ->
      restore_env(:control_plane_runtime, prev_runtime)
      restore_env(:control_plane_media_runtime, prev_media)
      restore_env(:control_plane_addon_update_policy_module, prev_mod)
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
      if body != nil do
        put_req_header(conn, "content-type", "application/json")
      else
        conn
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

  test "GET and PUT update-policy round-trip with strict validation" do
    get_conn = call_router(:get, "/v1/addons/example-addon/update-policy", nil, auth_headers())
    assert get_conn.status == 200
    assert %{"data" => %{"addon_id" => "example-addon"}} = Jason.decode!(get_conn.resp_body)

    put_conn =
      call_router(
        :put,
        "/v1/addons/example-addon/update-policy",
        %{"update_policy" => "manual_pin", "explicit_version_pin" => true},
        auth_headers()
      )

    assert put_conn.status == 200

    assert %{
             "data" => %{
               "addon_id" => "example-addon",
               "update_policy" => "manual_pin",
               "explicit_version_pin" => true,
               "assignments_updated" => 1,
               "rollouts_canceled" => 1
             }
           } = Jason.decode!(put_conn.resp_body)

    bad_pin =
      call_router(
        :put,
        "/v1/addons/example-addon/update-policy",
        %{"update_policy" => "manual_pin", "explicit_version_pin" => false},
        auth_headers()
      )

    assert bad_pin.status == 422

    bad_key =
      call_router(
        :put,
        "/v1/addons/example-addon/update-policy",
        %{"update_policy" => "manual_pin", "extra" => 1},
        auth_headers()
      )

    assert bad_key.status == 400

    bad_id =
      call_router(
        :put,
        "/v1/addons/BAD_ID!/update-policy",
        %{"update_policy" => "manual_pin"},
        auth_headers()
      )

    assert bad_id.status == 400

    not_found = call_router(:get, "/v1/addons/example-addon/other", nil, auth_headers())
    assert not_found.status == 404
  end
end
