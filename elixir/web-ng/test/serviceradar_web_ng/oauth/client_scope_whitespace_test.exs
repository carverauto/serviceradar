defmodule ServiceRadarWebNG.OAuth.ClientScopeWhitespaceTest do
  use ExUnit.Case, async: true

  alias ServiceRadarWebNG.OAuth.Client

  @moduletag :db_free

  # RFC 6749 section 3.3: scope-token separators are the space character only.
  test "the mobile client refuses scopes separated by other whitespace" do
    {:ok, mobile} = Client.fetch("serviceradar-mobile")

    for scope <- ["mobile\tmobile", "mobile\nmobile", "\t", "mobile\u00A0mobile"] do
      assert Client.normalize_scope(mobile, scope) == {:error, :invalid_scope},
             "expected #{inspect(scope)} to be refused"
    end

    assert Client.normalize_scope(mobile, "mobile mobile") == {:ok, "mobile"}
    assert Client.normalize_scope(mobile, "") == {:ok, "mobile"}
    assert Client.normalize_scope(mobile, nil) == {:ok, "mobile"}
  end

  test "the MCP client still accepts any whitespace" do
    {:ok, mcp} = Client.fetch("serviceradar-mcp")

    assert Client.normalize_scope(mcp, "mcp\tread") == {:ok, "mcp read"}
  end
end
