defmodule ServiceRadarWebNGWeb.Api.ApiRateLimitTest do
  @moduledoc """
  Regression coverage for #319: the `/api` scope must be rate-limited, not
  just authenticated (`:api_auth`), and the limit counts per user.

  Sends real tokens through the endpoint with the `:api_user` bucket shrunk to
  2 requests/minute. `ServiceRadarWebNGWeb.Plugs.ApiRateLimitRoutesTest` checks
  the other scopes.
  """

  use ServiceRadarWebNGWeb.ConnCase, async: false
  use ServiceRadarWebNG.AshTestHelpers

  alias ServiceRadar.Identity.OAuthClient.Credentials
  alias ServiceRadar.Security.RateLimiter

  @moduletag :web_ng_shared_fixture_db

  setup do
    # Shrink the production bucket so the flood test needs only three requests.
    # ConnCase empties the limiter's table before each test.
    previous = Application.get_env(:serviceradar_core, RateLimiter)

    Application.put_env(
      :serviceradar_core,
      RateLimiter,
      Keyword.put(
        previous || [],
        :buckets,
        Map.put(
          Keyword.get(previous || [], :buckets, %{}),
          :api_user,
          limit: 2,
          window_seconds: 60
        )
      )
    )

    on_exit(fn ->
      if is_nil(previous) do
        Application.delete_env(:serviceradar_core, RateLimiter)
      else
        Application.put_env(:serviceradar_core, RateLimiter, previous)
      end
    end)

    %{token: user_token()}
  end

  test "a user who floods the /api scope is denied, another user at the same address is not", %{token: token} do
    assert %{"entities" => _} =
             token |> api_conn() |> get(~p"/api/srql/catalog") |> json_response(200)

    assert %{"entities" => _} =
             token |> api_conn() |> get(~p"/api/srql/catalog") |> json_response(200)

    denied = token |> api_conn() |> get(~p"/api/srql/catalog")

    assert denied.status == 429
    assert get_resp_header(denied, "x-ratelimit-limit") == ["2"]
    assert get_resp_header(denied, "x-ratelimit-remaining") == ["0"]
    assert get_resp_header(denied, "retry-after") != []

    assert %{"entities" => _} =
             user_token() |> api_conn() |> get(~p"/api/srql/catalog") |> json_response(200)
  end

  test "unauthenticated flood is still 401 (auth runs before the limiter)", %{token: token} do
    conn = get(build_conn(), ~p"/api/srql/catalog")

    assert json_response(conn, 401)["error"] == "authentication_required"

    # The authorized route still has its full (shrunk-for-test) budget: the
    # unauthenticated request above never consumed it.
    assert %{"entities" => _} =
             token |> api_conn() |> get(~p"/api/srql/catalog") |> json_response(200)
  end

  # A bearer token that acts as a user of its own.
  defp user_token do
    owner = admin_user_fixture()

    {:ok, client, secret} =
      Credentials.create_client(owner.id,
        name: "API Rate Limit #{System.unique_integer([:positive])}",
        scopes: ["read"],
        actor: owner
      )

    conn =
      build_conn()
      |> Map.put(:remote_ip, {127, 0, 0, 1})
      |> post("/oauth/token", %{
        "grant_type" => "client_credentials",
        "client_id" => client.id,
        "client_secret" => secret
      })

    json_response(conn, 200)["access_token"]
  end

  defp api_conn(token) do
    build_conn()
    |> put_req_header("authorization", "Bearer #{token}")
    |> put_req_header("accept", "application/json")
  end
end
