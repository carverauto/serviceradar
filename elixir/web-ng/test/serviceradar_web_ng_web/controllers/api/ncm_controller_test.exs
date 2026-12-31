defmodule ServiceRadarWebNGWeb.Api.NcmControllerTest do
  use ExUnit.Case, async: true

  import Phoenix.ConnTest, only: [build_conn: 0]

  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNG.Ncm
  alias ServiceRadarWebNGWeb.Api.NcmController

  @moduletag :db_free

  test "RBAC denies viewer scope from verbatim NCM config reads, diffs, searches, and restores" do
    viewer_scope = %Scope{
      user: %{id: Ecto.UUID.generate(), role: :viewer, email: "viewer@example.net"},
      permissions: MapSet.new(["devices.view"])
    }

    assert {:error, :forbidden} = Ncm.authorize(viewer_scope, "ncm.configs.view")
    assert {:error, :forbidden} = Ncm.authorize(viewer_scope, "ncm.diagnostics.run")
    assert {:error, :forbidden} = Ncm.authorize(viewer_scope, "ncm.scripts.execute")
    assert {:error, :forbidden} = Ncm.authorize(viewer_scope, "ncm.configs.restore")

    conn =
      build_conn()
      |> Plug.Conn.assign(:current_scope, viewer_scope)
      |> NcmController.list_revisions(%{})

    assert conn.status == 403
  end

  test "search returns 403 when caller lacks ncm.configs.view" do
    no_perm_scope = %Scope{
      user: %{id: Ecto.UUID.generate(), role: :viewer, email: "viewer@example.net"},
      permissions: MapSet.new()
    }

    conn =
      build_conn()
      |> Plug.Conn.assign(:current_scope, no_perm_scope)
      |> NcmController.search(%{"q" => "snmp-server"})

    assert conn.status == 403
  end
end
