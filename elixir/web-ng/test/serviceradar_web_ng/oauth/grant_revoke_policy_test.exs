defmodule ServiceRadarWebNG.OAuth.GrantRevokePolicyTest do
  @moduledoc "Who may end a mobile sign-in, and that MCP grants kept their stricter rule."

  use ExUnit.Case, async: true

  alias ServiceRadar.Identity.McpOAuthGrant

  @moduletag :db_free

  @owner "00000000-0000-4000-8000-000000000001"
  @other "00000000-0000-4000-8000-000000000002"
  @mcp "settings.mcp.manage"
  @auth "settings.auth.manage"

  test "a user ends their own mobile sign-in without the MCP permission" do
    assert may_revoke?(actor(@owner, :viewer, []), "serviceradar-mobile")
  end

  test "a user cannot end another user's mobile sign-in, with or without the MCP permission" do
    refute may_revoke?(actor(@other, :viewer, []), "serviceradar-mobile")
    refute may_revoke?(actor(@other, :operator, [@mcp]), "serviceradar-mobile")
  end

  test "whoever manages authentication ends any mobile sign-in" do
    assert may_revoke?(actor(@other, :operator, [@auth]), "serviceradar-mobile")
  end

  test "an MCP grant still needs the MCP permission, even from its owner" do
    refute may_revoke?(actor(@owner, :viewer, []), "serviceradar-mcp")
    refute may_revoke?(actor(@owner, :operator, [@auth]), "serviceradar-mcp")
    assert may_revoke?(actor(@owner, :operator, [@mcp]), "serviceradar-mcp")
  end

  test "managing authentication gives no access to another user's MCP grant" do
    refute may_revoke?(actor(@other, :operator, [@auth, @mcp]), "serviceradar-mcp")
  end

  defp may_revoke?(actor, client_id) do
    grant =
      Ecto.put_meta(
        %McpOAuthGrant{id: Ecto.UUID.generate(), user_id: @owner, client_id: client_id, auth_method: :password},
        state: :loaded
      )

    Ash.can?({grant, :revoke}, actor)
  end

  defp actor(id, role, permissions), do: %{id: id, role: role, permissions: MapSet.new(permissions)}
end
