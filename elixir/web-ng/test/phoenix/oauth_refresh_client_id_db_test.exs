defmodule ServiceRadarWebNGWeb.OAuthRefreshClientIdDbTest do
  use ServiceRadarWebNGWeb.ConnCase, async: false
  use ServiceRadarWebNG.AshTestHelpers

  import ServiceRadarWebNGWeb.MobileOAuthHelpers

  alias ServiceRadarWebNG.OAuth.Server

  @moduletag :web_ng_shared_fixture_db

  setup do
    %{user: viewer_user_fixture()}
  end

  # Leaving out client_id on refresh is an MCP compatibility; the app must name itself.
  test "a mobile refresh without its client_id is refused and spends nothing", %{user: user} do
    {_grant, tokens} = sign_in(user, installation())

    assert Server.refresh(%{"refresh_token" => tokens.refresh_token}) == {:error, :invalid_grant}

    assert Server.refresh(%{"refresh_token" => tokens.refresh_token, "client_id" => "serviceradar-mcp"}) ==
             {:error, :invalid_grant}

    assert {:ok, _} = refresh(tokens.refresh_token)
  end
end
