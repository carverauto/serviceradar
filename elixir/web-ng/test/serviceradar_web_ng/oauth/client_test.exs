defmodule ServiceRadarWebNG.OAuth.ClientTest do
  use ExUnit.Case, async: true

  alias ServiceRadarWebNG.OAuth.Client

  @moduletag :db_free

  @redirect_uri "com.serviceradar.mobile:/oauth/callback"

  test "the mobile client accepts only its exact redirect" do
    {:ok, client} = Client.fetch("serviceradar-mobile")
    assert Client.redirect_allowed?(client, @redirect_uri)

    for rejected <- [
          @redirect_uri <> "/",
          @redirect_uri <> "?next=x",
          "com.serviceradar.mobile://oauth/callback",
          "COM.serviceradar.mobile:/oauth/callback",
          "http://127.0.0.1:43721/callback",
          "https://antigravity.google/oauth-callback",
          nil
        ] do
      refute Client.redirect_allowed?(client, rejected), "expected #{inspect(rejected)} to be rejected"
    end
  end

  test "the MCP client does not accept the mobile redirect" do
    {:ok, client} = Client.fetch("serviceradar-mcp")
    refute Client.redirect_allowed?(client, @redirect_uri)
  end

  test "a client is granted only its own scopes" do
    {:ok, mobile} = Client.fetch("serviceradar-mobile")
    assert Client.normalize_scope(mobile, nil) == {:ok, "mobile"}
    assert Client.normalize_scope(mobile, "") == {:ok, "mobile"}

    for scope <- ["read", "mobile read", "mobile admin", "write", ["mobile"]] do
      assert Client.normalize_scope(mobile, scope) == {:error, :invalid_scope}
    end

    {:ok, mcp} = Client.fetch("serviceradar-mcp")
    assert Client.normalize_scope(mcp, "read mcp") == {:ok, "mcp read"}
    assert Client.normalize_scope(mcp, "mobile") == {:error, :invalid_scope}
  end

  test "an unregistered client is unknown" do
    assert Client.fetch("serviceradar-other") == :error
    assert Client.fetch(nil) == :error
  end
end
