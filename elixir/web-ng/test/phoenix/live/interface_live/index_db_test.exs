defmodule ServiceRadarWebNGWeb.InterfaceLive.IndexDbTest do
  use ServiceRadarWebNGWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Phoenix.LiveView.Socket
  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNG.AshTestHelpers
  alias ServiceRadarWebNG.RBAC
  alias ServiceRadarWebNG.Repo
  alias ServiceRadarWebNGWeb.DeviceLive.InterfaceData
  alias ServiceRadarWebNGWeb.DeviceLive.InterfaceRuntime

  @moduletag :web_ng_shared_fixture_db

  test "the list shows how many interfaces match, not only how many are on the page", %{conn: conn} do
    device = "interface-list-#{System.unique_integer([:positive])}"
    now = DateTime.utc_now(:second)

    Repo.insert_all("ocsf_devices", [%{uid: device}])

    Repo.insert_all(
      "discovered_interfaces",
      for(n <- 1..3, do: %{device_id: device, interface_uid: "port-#{n}", timestamp: now})
    )

    query = ~s(in:interfaces device_id:"#{device}" time:last_7d sort:timestamp:desc limit:2)
    conn = log_in_user(conn, AshTestHelpers.admin_user_fixture())

    {:ok, _view, html} = live(conn, ~p"/interfaces?#{[q: query]}")

    assert html =~ "Showing 2 of 3 results"
    assert html =~ "Page 1 of 2"
  end

  describe "collection changes from an open interface list" do
    setup do
      :ok = AshTestHelpers.ensure_admin_user()
      user = AshTestHelpers.admin_user_fixture()
      device = "sr:if-collection-#{System.unique_integer([:positive])}"
      uid = "ifindex:7"
      Repo.insert_all("ocsf_devices", [%{uid: device}])

      row = %{
        "interface_uid" => uid,
        "if_index" => 7,
        "available_metrics" => [
          %{"name" => "ifInOctets", "oid" => "1.3.6.1.2.1.2.2.1.10"},
          %{"name" => "ifOutOctets", "oid" => "1.3.6.1.2.1.2.2.1.16"}
        ],
        "metrics_enabled" => false
      }

      scope = Scope.for_user(user, permissions: MapSet.new(["devices.update", "example.stale"]))

      socket = %Socket{
        assigns: %{
          __changed__: %{},
          current_scope: scope,
          flash: %{},
          device_uid: device,
          network_interfaces: [row],
          selected_interfaces: MapSet.new([uid]),
          favorited_interfaces: MapSet.new([uid]),
          metrics_enabled_interfaces: MapSet.new(),
          interface_metrics_pending: %{},
          interface_metrics_busy: false,
          show_interfaces_bulk_edit: false
        }
      }

      %{socket: socket, uid: uid, user: user}
    end

    test "an editor loses update access before a queued save or bulk submit", %{socket: socket, uid: uid, user: user} do
      editing = InterfaceRuntime.open_bulk_edit(socket)
      assert editing.assigns.show_interfaces_bulk_edit
      queued = InterfaceRuntime.toggle_metrics(socket, uid, :unused)
      assert queued.assigns.interface_metrics_busy
      timer = queued.assigns.interface_metrics_flush_timer
      on_exit(fn -> Process.cancel_timer(timer) end)
      assert MapSet.member?(queued.assigns.metrics_enabled_interfaces, uid)
      assert RBAC.can?(queued.assigns.current_scope, "devices.update")
      refute MapSet.member?(queued.assigns.current_scope.permissions, "example.stale")

      user
      |> Ash.Changeset.for_update(:update_role, %{role: :viewer}, actor: AshTestHelpers.system_actor())
      |> Ash.update!()

      assert {:error, :permission_revoked} =
               RBAC.authorize_current(socket.assigns.current_scope, ["devices.update"])

      token = queued.assigns.interface_metrics_flush_token
      assert InterfaceRuntime.flush_interface_metrics(queued, make_ref(), :unused) == queued

      for denied <- [
            InterfaceRuntime.open_bulk_edit(socket),
            InterfaceRuntime.apply_bulk_edit(editing, %{"action" => "enable_metrics"}, :unused),
            InterfaceRuntime.toggle_metrics(socket, uid, :unused),
            InterfaceRuntime.enable_favorited_metrics(socket, :unused),
            InterfaceRuntime.flush_interface_metrics(queued, token, :unused)
          ] do
        assert denied.assigns.flash["error"] =~ "permission"
        refute RBAC.can?(denied.assigns.current_scope, "devices.update")
        assert denied.assigns.interface_metrics_pending == %{}
        refute denied.assigns.interface_metrics_busy
        refute denied.assigns.show_interfaces_bulk_edit
        refute MapSet.member?(denied.assigns.metrics_enabled_interfaces, uid)
        refute hd(denied.assigns.network_interfaces)["metrics_enabled"]
      end

      assert %{rows: [[0]]} =
               Repo.query!(
                 "SELECT count(*) FROM platform.interface_settings WHERE device_id = $1 AND interface_uid = $2",
                 [socket.assigns.device_uid, uid]
               )
    end

    test "a current writer still needs a successful settings read", %{socket: socket, uid: uid} do
      rows = InterfaceData.apply_interface_settings(socket.assigns.network_interfaces, :unread)
      unread = Phoenix.Component.assign(socket, :network_interfaces, rows)

      for result <- [
            InterfaceRuntime.toggle_metrics(unread, uid, :unused),
            InterfaceRuntime.apply_bulk_edit(unread, %{"action" => "disable_metrics"}, :unused),
            InterfaceRuntime.enable_favorited_metrics(unread, :unused)
          ] do
        assert result.assigns.flash["error"] =~ "Interface settings could not be loaded"
        assert result.assigns.interface_metrics_pending == %{}
      end
    end
  end
end
