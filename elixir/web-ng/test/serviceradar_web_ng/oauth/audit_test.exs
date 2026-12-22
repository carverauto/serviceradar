defmodule ServiceRadarWebNG.OAuth.AuditTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.Security.SecurityEvent
  alias ServiceRadarWebNG.OAuth.Audit

  @moduletag :db_free

  @events ~w(authorize_approved authorize_denied token_issued refreshed refresh_reuse
             grant_revoked idp_refresh_denied slo_revoked)a

  # An event with a kind the resource does not accept is dropped by the
  # background recorder, so nothing else would notice.
  test "every event has a kind the security log accepts, and only MCP uses the MCP kinds" do
    for event <- @events do
      {mcp, severity} = Audit.kind(event, "serviceradar-mcp")
      {mobile, ^severity} = Audit.kind(event, "serviceradar-mobile")

      assert mcp in SecurityEvent.kinds()
      assert mobile in SecurityEvent.kinds()
      assert String.starts_with?(to_string(mcp), "mcp_")
      refute String.starts_with?(to_string(mobile), "mcp_")
    end
  end
end
