defmodule ServiceRadarWebNGWeb.Api.NcmControllerTest do
  use ExUnit.Case, async: true

  import Phoenix.ConnTest, only: [build_conn: 0]

  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNG.Ncm
  alias ServiceRadarWebNGWeb.Api.NcmController
  alias ServiceRadarWebNGWeb.OpenAPI.AdminSpec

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

  test "create_execution rejects restore and unknown kinds so ncm.operate cannot launch restores" do
    admin_scope = %Scope{
      user: %{id: Ecto.UUID.generate(), role: :admin, email: "admin@example.net"},
      permissions:
        MapSet.new([
          "ncm.configs.view",
          "ncm.diagnostics.run",
          "ncm.scripts.execute",
          "ncm.configs.restore"
        ])
    }

    restore_conn =
      build_conn()
      |> Plug.Conn.assign(:current_scope, admin_scope)
      |> NcmController.create_execution(%{"kind" => "restore", "restore_revision_id" => Ecto.UUID.generate()})

    assert restore_conn.status == 422

    unknown_conn =
      build_conn()
      |> Plug.Conn.assign(:current_scope, admin_scope)
      |> NcmController.create_execution(%{"kind" => "unknown_op"})

    assert unknown_conn.status == 422
  end

  test "AdminSpec OpenAPI document publishes /api/v1/ncm operations and required query params" do
    doc = AdminSpec.document()
    paths = doc["paths"]

    assert get_in(paths, ["/api/v1/ncm/revisions", "get"])
    assert get_in(paths, ["/api/v1/ncm/diff", "get"])
    assert get_in(paths, ["/api/v1/ncm/search", "post"])
    assert get_in(paths, ["/api/v1/ncm/executions", "post"])
    assert get_in(paths, ["/api/v1/ncm/restore", "post"])
    assert get_in(doc, ["components", "schemas", "NcmExecutionRequest"])

    stanza_params = get_in(paths, ["/api/v1/ncm/stanzas", "get", "parameters"])
    assert Enum.any?(stanza_params, &(&1["name"] == "revision_id" and &1["required"] == true))

    diff_params = get_in(paths, ["/api/v1/ncm/diff", "get", "parameters"])
    assert Enum.any?(diff_params, &(&1["name"] == "from" and &1["required"] == true))
    assert Enum.any?(diff_params, &(&1["name"] == "to" and &1["required"] == true))
    assert Enum.any?(diff_params, &(&1["name"] == "stanza_kind" and &1["required"] == false))
  end

  test "launch_execution requires explicit target_query when devices list is empty" do
    admin_scope = %Scope{
      user: %{id: Ecto.UUID.generate(), role: :admin, email: "admin@example.net"},
      permissions:
        MapSet.new([
          "ncm.configs.view",
          "ncm.diagnostics.run",
          "ncm.scripts.execute",
          "ncm.configs.restore"
        ])
    }

    assert {:error, :target_query_required} =
             Ncm.launch_execution(admin_scope, %{kind: :backup}, [])
  end
end
