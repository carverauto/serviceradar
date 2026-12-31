defmodule ServiceRadarWebNGWeb.Api.RuntimeFeatureSettingsControllerTest do
  use ExUnit.Case, async: false

  import Phoenix.ConnTest, only: [build_conn: 0, json_response: 2]
  import Plug.Conn, only: [assign: 3]

  alias ServiceRadar.Security.RuntimeFeatureSettings
  alias ServiceRadar.Security.RuntimeFeatureSettingsRuntime
  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNG.Dashboards.PackageRetentionWorker
  alias ServiceRadarWebNGWeb.Api.RuntimeFeatureSettingsController
  alias ServiceRadarWebNGWeb.RuntimeFeatureTogglesComponents

  @moduletag :db_free

  describe "GET /api/v1/settings/runtime-features" do
    test "returns only groups and keys permitted for the caller" do
      edge_scope = scope_with_permissions(["settings.edge.manage"])

      conn =
        build_conn()
        |> assign(:current_scope, edge_scope)
        |> RuntimeFeatureSettingsController.index(%{})

      body = json_response(conn, 200)
      assert Map.keys(body["groups"]) == ["remote_access"]

      keys = Enum.map(body["groups"]["remote_access"], & &1["key"])

      assert Enum.sort(keys) == [
               "remote_access_app_enabled",
               "remote_access_desktop_rdp_enabled",
               "remote_access_tcp_enabled"
             ]

      sample = hd(body["groups"]["remote_access"])
      assert Map.has_key?(sample, "effective_enabled")
      assert Map.has_key?(sample, "db_override")
      assert Map.has_key?(sample, "bootstrap_default")
      assert sample["source"] in ["database", "bootstrap_default"]
      assert is_map(sample["availability"])
      assert sample["requires_permission"] == "settings.edge.manage"
    end

    test "returns empty groups map when caller holds no settings permissions" do
      conn =
        build_conn()
        |> assign(:current_scope, scope_with_permissions([]))
        |> RuntimeFeatureSettingsController.index(%{})

      assert %{"groups" => %{}} = json_response(conn, 200)
    end
  end

  describe "GET /api/v1/settings/runtime-features/:group" do
    test "returns 404 for unknown group" do
      conn =
        build_conn()
        |> assign(:current_scope, scope_with_permissions(["settings.mcp.manage"]))
        |> RuntimeFeatureSettingsController.show(%{"group" => "nonexistent"})

      assert %{"error" => "not_found"} = json_response(conn, 404)
    end

    test "returns 403 when caller lacks permission for the group" do
      conn =
        build_conn()
        |> assign(:current_scope, scope_with_permissions(["settings.edge.manage"]))
        |> RuntimeFeatureSettingsController.show(%{"group" => "mcp"})

      assert %{"error" => "forbidden"} = json_response(conn, 403)
    end

    test "returns structured MCP toggles including live cache override" do
      orig_mcp = Application.get_env(:serviceradar_web_ng, :mcp_enabled)

      on_exit(fn ->
        if is_nil(orig_mcp),
          do: Application.delete_env(:serviceradar_web_ng, :mcp_enabled),
          else: Application.put_env(:serviceradar_web_ng, :mcp_enabled, orig_mcp)

        RuntimeFeatureSettingsRuntime.put_record(nil)
      end)

      if is_nil(Process.whereis(RuntimeFeatureSettingsRuntime)) do
        start_supervised!(RuntimeFeatureSettingsRuntime)
      end

      Application.put_env(:serviceradar_web_ng, :mcp_enabled, false)
      RuntimeFeatureSettingsRuntime.put_record(%{mcp_enabled: true, revision: 7, updated_at: nil})

      conn =
        build_conn()
        |> assign(:current_scope, scope_with_permissions(["settings.mcp.manage"]))
        |> RuntimeFeatureSettingsController.show(%{"group" => "mcp"})

      body = json_response(conn, 200)
      assert body["group"] == "mcp"
      assert body["revision"] == 7

      mcp_toggle = Enum.find(body["toggles"], &(&1["key"] == "mcp_enabled"))
      assert mcp_toggle["effective_enabled"] == true
      assert mcp_toggle["db_override"] == true
      assert mcp_toggle["bootstrap_default"] == false
      assert mcp_toggle["source"] == "database"
      assert mcp_toggle["requires_permission"] == "settings.mcp.manage"
    end
  end

  describe "PATCH /api/v1/settings/runtime-features/:group" do
    test "returns 404 for unknown group" do
      conn =
        build_conn()
        |> assign(:current_scope, scope_with_permissions(["settings.mcp.manage"]))
        |> RuntimeFeatureSettingsController.update(%{"group" => "unknown", "mcp_enabled" => true})

      assert %{"error" => "not_found"} = json_response(conn, 404)
    end

    test "returns 400 for unknown key and 422 for non-boolean value" do
      scope = scope_with_permissions(["settings.mcp.manage"])

      conn_key =
        build_conn()
        |> assign(:current_scope, scope)
        |> RuntimeFeatureSettingsController.update(%{"group" => "mcp", "bogus_key" => true})

      assert %{"error" => "invalid_toggle_key"} = json_response(conn_key, 400)

      conn_val =
        build_conn()
        |> assign(:current_scope, scope)
        |> RuntimeFeatureSettingsController.update(%{"group" => "mcp", "mcp_enabled" => "true"})

      assert %{"error" => "invalid_toggle_value"} = json_response(conn_val, 422)
    end

    test "returns 403 when updating SSH key with only settings.edge.manage" do
      scope = scope_with_permissions(["settings.edge.manage"])

      conn =
        build_conn()
        |> assign(:current_scope, scope)
        |> RuntimeFeatureSettingsController.update(%{
          "group" => "remote_access",
          "remote_access_ssh_enabled" => true
        })

      assert %{"error" => "forbidden"} = json_response(conn, 403)
    end
  end

  test "every group in RuntimeFeatureSettings has at least one owning permission" do
    for group <- RuntimeFeatureSettings.groups() do
      assert RuntimeFeatureSettings.permissions_for_group(group) != []
      assert RuntimeFeatureSettings.update_action_for_group(group)
    end
  end

  test "load_toggles/2 slices shared groups per settings page" do
    addon_toggles =
      RuntimeFeatureTogglesComponents.load_toggles(:artifact_sync, [:native_addon_auto_sync])

    assert Enum.map(addon_toggles, & &1.key) == ["native_addon_auto_sync"]

    plugin_toggles =
      RuntimeFeatureTogglesComponents.load_toggles(:artifact_sync, [
        :first_party_plugin_auto_sync
      ])

    assert Enum.map(plugin_toggles, & &1.key) == ["first_party_plugin_auto_sync"]
  end

  test "PackageRetentionWorker keeps cron schedule when disabled and skips perform via runtime override" do
    orig = Application.get_env(:serviceradar_web_ng, :dashboard_package_retention)

    on_exit(fn ->
      if is_nil(orig),
        do: Application.delete_env(:serviceradar_web_ng, :dashboard_package_retention),
        else: Application.put_env(:serviceradar_web_ng, :dashboard_package_retention, orig)

      RuntimeFeatureSettingsRuntime.put_record(nil)
    end)

    if is_nil(Process.whereis(RuntimeFeatureSettingsRuntime)) do
      start_supervised!(RuntimeFeatureSettingsRuntime)
    end

    Application.put_env(:serviceradar_web_ng, :dashboard_package_retention,
      enabled?: false,
      cron: "15 4 * * *"
    )

    assert PackageRetentionWorker.schedule() == "15 4 * * *"

    RuntimeFeatureSettingsRuntime.put_record(%{dashboard_package_retention_enabled: false})
    assert :ok = PackageRetentionWorker.perform(%Oban.Job{args: %{}})
  end

  defp scope_with_permissions(permissions) do
    %Scope{
      user: %{id: Ecto.UUID.generate(), email: "operator@example.test", role: :viewer},
      permissions: MapSet.new(permissions)
    }
  end
end
