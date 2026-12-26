defmodule ServiceRadarWebNGWeb.Api.OAuthClientRevocationDbTest do
  use ServiceRadarWebNGWeb.ConnCase, async: false
  use ServiceRadarWebNG.AshTestHelpers

  alias ServiceRadar.Identity.OAuthClient
  alias ServiceRadar.Identity.OAuthClient.Credentials

  @moduletag :web_ng_shared_fixture_db

  setup do
    previous = Application.get_env(:serviceradar_web_ng, :mcp_enabled, false)
    Application.put_env(:serviceradar_web_ng, :mcp_enabled, true)
    on_exit(fn -> Application.put_env(:serviceradar_web_ng, :mcp_enabled, previous) end)

    %{owner: admin_user_fixture()}
  end

  test "an access token ends with the client it was issued to, on every API pipeline", %{owner: owner} do
    {_client, healthy} = client_token(owner)

    for {ending, end_client} <- endings() do
      {client, token} = client_token(owner)
      assert {ending, statuses(token)} == {ending, [api_auth: 200, api_key_auth: 200, mcp: 200]}

      end_client.(client)

      assert {ending, statuses(token)} == {ending, [api_auth: 401, api_key_auth: 401, mcp: 401]}
    end

    # The same owner's other client is not affected.
    assert statuses(healthy) == [api_auth: 200, api_key_auth: 200, mcp: 200]
  end

  defp endings do
    past = DateTime.shift(DateTime.utc_now(), minute: -1)

    [
      revoked: &OAuthClient.revoke!(&1, %{}, actor: system_actor()),
      disabled: &OAuthClient.disable!(&1, %{}, actor: system_actor()),
      expired: &OAuthClient.update!(&1, %{expires_at: past}, actor: system_actor()),
      deleted: &OAuthClient.destroy!(&1, actor: system_actor())
    ]
  end

  # One route on each pipeline that accepts these tokens.
  defp statuses(token) do
    initialize = %{
      "jsonrpc" => "2.0",
      "id" => 1,
      "method" => "initialize",
      "params" => %{
        "protocolVersion" => "2025-03-26",
        "capabilities" => %{},
        "clientInfo" => %{"name" => "example-client", "version" => "0.0.1"}
      }
    }

    [
      api_auth: get(request(token), "/api/devices").status,
      api_key_auth: get(request(token), "/api/admin/edge-packages").status,
      mcp: post(request(token), "/mcp", initialize).status
    ]
  end

  defp request(token) do
    build_conn()
    |> put_req_header("authorization", "Bearer #{token}")
    |> put_req_header("accept", "application/json")
    |> put_req_header("content-type", "application/json")
  end

  defp client_token(owner) do
    {:ok, client, secret} =
      Credentials.create_client(owner.id,
        name: "Example client #{System.unique_integer([:positive])}",
        scopes: ["read", "mcp"],
        actor: system_actor()
      )

    response =
      post(build_conn(), "/oauth/token", %{
        "grant_type" => "client_credentials",
        "client_id" => client.id,
        "client_secret" => secret
      })

    {client, json_response(response, 200)["access_token"]}
  end
end
