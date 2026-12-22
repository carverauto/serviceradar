defmodule ServiceRadarWebNG.OAuth.ClientScopeListTest do
  use ExUnit.Case, async: true

  alias ServiceRadarWebNG.OAuth.Client

  @moduletag :db_free

  # Before mobile sign-in, MCP authorization requests could send `scope[]=mcp&scope[]=read`.
  test "the MCP client accepts a list of scopes" do
    {:ok, mcp} = Client.fetch("serviceradar-mcp")

    assert Client.normalize_scope(mcp, ["mcp", "read"]) == {:ok, "mcp read"}
    assert Client.normalize_scope(mcp, ["read", "mcp"]) == {:ok, "mcp read"}
    assert Client.normalize_scope(mcp, ["mcp"]) == {:ok, "mcp"}
    assert Client.normalize_scope(mcp, ["mcp", "admin"]) == {:error, :invalid_scope}
    assert Client.normalize_scope(mcp, [%{"a" => "mcp"}]) == {:error, :invalid_scope}
  end

  test "the mobile client still refuses a list of scopes" do
    {:ok, mobile} = Client.fetch("serviceradar-mobile")

    assert Client.normalize_scope(mobile, ["mobile"]) == {:error, :invalid_scope}
  end
end
