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

    assert {:error, :conflicting_target_selection} =
             Ncm.launch_execution(
               admin_scope,
               %{kind: :backup, target_query: "in:devices uid:sr:other"},
               [%{device_uid: "sr:edge-1"}]
             )
  end

  test "scope_actor preserves effective permissions and role_profile_id when scope.permissions is nil" do
    profile_id = Ecto.UUID.generate()

    scope =
      Scope.for_user(%{
        id: Ecto.UUID.generate(),
        role: :operator,
        role_profile_id: profile_id,
        email: "op@example.net"
      })

    actor = Ncm.scope_actor(scope)
    assert actor.role_profile_id == profile_id
    assert %MapSet{} = actor.permissions
    assert MapSet.member?(actor.permissions, "ncm.configs.view")
  end

  test "malformed API payloads return 422 instead of raising" do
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

    for bad_exec <- [
          %{"kind" => "backup", "devices" => "not-a-list"},
          %{"kind" => "backup", "devices" => ["not-an-object"]},
          %{"kind" => "script", "variables" => ["not-a-map"]},
          %{"kind" => "backup", "target_query" => 123},
          %{"kind" => "backup", "vendor_syntax" => 123},
          %{"kind" => "script", "script_id" => "not-a-uuid"},
          %{"kind" => "backup", "approval_required" => "yes"},
          %{"kind" => "script", "rollback_on_failure" => "yes"},
          %{"kind" => "backup", "config_kind" => "bogus"},
          %{"kind" => "script", "config_kind" => "startup"},
          %{"kind" => "diagnostic", "config_kind" => "running"},
          %{"kind" => "diagnostic", "approval_required" => true},
          %{"kind" => "backup", "rollback_on_failure" => true}
        ] do
      conn =
        build_conn()
        |> Plug.Conn.assign(:current_scope, admin_scope)
        |> NcmController.create_execution(bad_exec)

      assert conn.status == 422, "expected 422 for #{inspect(bad_exec)}, got #{conn.status}"
    end

    bad_search =
      build_conn()
      |> Plug.Conn.assign(:current_scope, admin_scope)
      |> NcmController.search(%{"q" => 123})

    assert bad_search.status == 422

    bad_capture =
      build_conn()
      |> Plug.Conn.assign(:current_scope, admin_scope)
      |> NcmController.capture(%{"device_uid" => 42})

    assert bad_capture.status == 422

    bad_restore =
      build_conn()
      |> Plug.Conn.assign(:current_scope, admin_scope)
      |> NcmController.restore(%{"revision_id" => "not-a-uuid", "device_uid" => 42})

    assert bad_restore.status == 422
  end

  test "DiffComponents side-by-side mode aligns paired replacements and renders inline word highlights" do
    alias ServiceRadarWebNGWeb.NcmLive.DiffComponents

    require Phoenix.LiveViewTest

    diff_result = %{
      "lines_added" => 1,
      "lines_removed" => 1,
      "unified_patch" => "@@ -1,2 +1,2 @@\n-hostname edge01\n+hostname core01\n interface Eth1\n",
      "hunks" => [
        %{
          "old_start" => 1,
          "old_count" => 2,
          "new_start" => 1,
          "new_count" => 2,
          "lines" => [
            %{
              "kind" => "removed",
              "old_line" => 1,
              "new_line" => nil,
              "text" => "hostname edge01",
              "word_spans" => [
                %{"kind" => "equal", "text" => "hostname "},
                %{"kind" => "removed", "text" => "edge01"}
              ]
            },
            %{
              "kind" => "added",
              "old_line" => nil,
              "new_line" => 1,
              "text" => "hostname core01",
              "word_spans" => [
                %{"kind" => "equal", "text" => "hostname "},
                %{"kind" => "added", "text" => "core01"}
              ]
            },
            %{
              "kind" => "context",
              "old_line" => 2,
              "new_line" => 2,
              "text" => "interface Eth1",
              "word_spans" => []
            }
          ]
        }
      ]
    }

    rows = DiffComponents.side_by_side_rows(hd(diff_result["hunks"])["lines"])
    assert [{%{"kind" => "removed"}, %{"kind" => "added"}}, {%{"kind" => "context"}, %{"kind" => "context"}}] = rows

    html =
      Phoenix.LiveViewTest.render_component(&DiffComponents.compare_panel/1,
        diff_form: Phoenix.Component.to_form(%{}, as: :diff),
        revisions: [],
        diff_result: diff_result,
        diff_mode: "side_by_side"
      )

    assert html =~ "bg-red-500/25 font-semibold"
    assert html =~ "bg-emerald-500/25 font-semibold"
    assert html =~ "edge01"
    assert html =~ "core01"
  end
end
