defmodule ServiceRadarWebNG.OAuth.ClientScopeSyntaxTest do
  use ExUnit.Case, async: true

  alias ServiceRadarWebNG.OAuth.Client

  @moduletag :db_free

  # RFC 6749 section 3.3: scopes are separated by spaces. Only MCP clients keep
  # the comma and list forms they already send.
  test "the mobile client accepts space-separated scopes only" do
    {:ok, mobile} = Client.fetch("serviceradar-mobile")

    assert Client.normalize_scope(mobile, "mobile") == {:ok, "mobile"}
    assert Client.normalize_scope(mobile, " mobile ") == {:ok, "mobile"}
    assert Client.normalize_scope(mobile, nil) == {:ok, "mobile"}

    for scope <- [",", "mobile,", ",mobile", "mobile,mobile"] do
      assert Client.normalize_scope(mobile, scope) == {:error, :invalid_scope},
             "expected #{inspect(scope)} to be refused"
    end
  end

  test "the MCP client keeps comma-separated and list scopes" do
    {:ok, mcp} = Client.fetch("serviceradar-mcp")

    assert Client.normalize_scope(mcp, "mcp,read") == {:ok, "mcp read"}
    assert Client.normalize_scope(mcp, "mcp, read") == {:ok, "mcp read"}
    assert Client.normalize_scope(mcp, ["mcp", "read"]) == {:ok, "mcp read"}
  end
end
