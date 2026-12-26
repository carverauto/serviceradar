defmodule ServiceRadarWebNGWeb.Auth.DevToolsOnMountTest do
  use ExUnit.Case, async: false

  alias Phoenix.LiveView.Socket
  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNGWeb.UserAuth

  @moduletag :db_free

  setup do
    previous = Application.fetch_env(:serviceradar_web_ng, :dev_routes)
    Application.put_env(:serviceradar_web_ng, :dev_routes, true)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:serviceradar_web_ng, :dev_routes, value)
        :error -> Application.delete_env(:serviceradar_web_ng, :dev_routes)
      end
    end)
  end

  test "continues for a user who can manage RBAC" do
    assert {:cont, _socket} = mount_with(scope(["settings.rbac.manage"]))
  end

  test "sends an anonymous visitor to log-in" do
    assert {:halt, socket} = mount_with(Scope.for_user(nil))
    assert {:redirect, %{to: "/users/log-in"}} = socket.redirected
  end

  test "refuses an admin role whose effective permissions lack RBAC management" do
    assert {:halt, socket} = mount_with(scope(["settings.jobs.manage"]))
    assert {:redirect, %{to: "/dashboard"}} = socket.redirected
  end

  test "refuses an administrator while the flag is off, unset, nil, or non-boolean" do
    for flag_setting <- [:delete, nil, false, "true", 1] do
      case flag_setting do
        :delete -> Application.delete_env(:serviceradar_web_ng, :dev_routes)
        value -> Application.put_env(:serviceradar_web_ng, :dev_routes, value)
      end

      assert {:halt, socket} = mount_with(scope(["settings.rbac.manage"]))
      assert {:redirect, %{to: "/dashboard"}} = socket.redirected
    end
  end

  defp mount_with(scope) do
    socket = %Socket{
      endpoint: ServiceRadarWebNGWeb.Endpoint,
      assigns: %{__changed__: %{}, flash: %{}, current_scope: scope}
    }

    UserAuth.on_mount(:require_dev_tools_access, %{}, %{}, socket)
  end

  defp scope(permissions) do
    Scope.for_user(
      %{id: Ecto.UUID.generate(), email: "dev-tools@example.com", role: :admin},
      permissions: MapSet.new(permissions)
    )
  end
end
