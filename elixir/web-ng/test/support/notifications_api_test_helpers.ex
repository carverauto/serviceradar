defmodule ServiceRadarWebNGWeb.NotificationsApiTestHelpers do
  @moduledoc """
  Shared API authentication and fixture helpers for `/api/admin/notifications/*`
  controller test suites.
  """

  import Plug.Conn, only: [put_req_header: 3]

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Identity.ApiToken
  alias ServiceRadar.Identity.OAuthClient.Credentials
  alias ServiceRadarWebNG.Auth.Guardian

  @actor SystemActor.system(:notifications_api_test)

  @doc "Creates a persisted user-bound `ApiToken` and returns `{record, raw_token}`."
  def api_key_for(user, scope \\ "write") do
    token = "sr_test_" <> Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)

    record =
      ApiToken
      |> Ash.Changeset.for_create(
        :create,
        %{name: "Notifications test key", user_id: user.id, scope: scope, token: token},
        actor: @actor
      )
      |> Ash.create!(actor: @actor)

    {record, token}
  end

  @doc "Builds a request conn authenticated with an `x-api-key` header."
  def key_conn(conn, raw_key) do
    put_req_header(conn, "x-api-key", raw_key)
  end

  @doc "Builds an OAuth API bearer token for `user` with `scopes`."
  def bearer_conn(conn, user, scopes \\ ["write"]) do
    {:ok, client, _secret} =
      Credentials.create_client(user.id,
        name: "notif-oauth-#{Ash.UUID.generate()}",
        scopes: scopes,
        actor: @actor
      )

    {:ok, token, _claims} =
      Guardian.create_api_token(user, scopes: scopes, claims: %{"client_id" => client.id})

    put_req_header(conn, "authorization", "Bearer #{token}")
  end
end
