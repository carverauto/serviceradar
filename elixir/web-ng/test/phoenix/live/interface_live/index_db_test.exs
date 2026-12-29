defmodule ServiceRadarWebNGWeb.InterfaceLive.IndexDbTest do
  use ServiceRadarWebNGWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Phoenix.LiveView.Socket
  alias ServiceRadar.Inventory.InterfaceSettings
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

    test "an editor who loses update access sees the saved Sysmon selection without controls", %{
      socket: socket,
      conn: conn,
      user: user,
      uid: uid
    } do
      device = socket.assigns.device_uid

      Repo.insert_all("discovered_interfaces", [
        %{
          timestamp: DateTime.utc_now(:second),
          device_id: device,
          interface_uid: uid,
          if_name: "example0",
          if_index: 7,
          metadata: %{"source" => "sysmon"},
          available_metrics: []
        }
      ])

      selected = ["network.packets_recv"]

      assert {:ok, _} =
               InterfaceSettings.upsert(device, uid, %{sysmon_metrics_selected: selected}, scope: Scope.for_user(user))

      {:ok, view, _} = live(log_in_user(conn, user), ~p"/devices/#{device}/interfaces/#{uid}")
      selector = "#sysmon-interface-metrics [phx-click=toggle_metric]"
      button = selector <> "[phx-value-metric='network.packets_recv']"
      assert has_element?(view, button <> "[aria-pressed=true]:not([disabled])")

      user
      |> Ash.Changeset.for_update(:update_role, %{role: :viewer}, actor: AshTestHelpers.system_actor())
      |> Ash.update!()

      assert view |> element(button) |> render_click() =~ "permission"
      refute has_element?(view, selector)
      assert has_element?(view, "#sysmon-interface-metrics", "1 of 4 selected")
      assert has_element?(view, "[data-metric='network.packets_recv']", "Selected")
      assert has_element?(view, "[data-metric='network.packets_sent']", "Hidden")

      assert render_click(view, "toggle_metric", %{"metric" => "network.packets_sent"}) =~ "permission"
      refute has_element?(view, selector)
      assert {:ok, saved} = InterfaceSettings.get_by_interface(device, uid, actor: AshTestHelpers.system_actor())
      assert saved.sysmon_metrics_selected == selected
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
            InterfaceRuntime.toggle_favorite(socket, uid, :unused),
            InterfaceRuntime.toggle_metrics(socket, uid, :unused),
            InterfaceRuntime.enable_favorited_metrics(socket, :unused),
            InterfaceRuntime.flush_interface_metrics(queued, token, :unused)
          ] do
        assert denied.assigns.flash["error"] =~ "permission"
        refute RBAC.can?(denied.assigns.current_scope, "devices.update")
        assert denied.assigns.interface_metrics_pending == %{}
        refute denied.assigns.interface_metrics_busy
        refute denied.assigns.show_interfaces_bulk_edit
        assert denied.assigns.favorited_interfaces == MapSet.new([uid])
        refute MapSet.member?(denied.assigns.metrics_enabled_interfaces, uid)
        refute hd(denied.assigns.network_interfaces)["metrics_enabled"]
      end

      assert %{rows: [[0]]} =
               Repo.query!(
                 "SELECT count(*) FROM platform.interface_settings WHERE device_id = $1 AND interface_uid = $2",
                 [socket.assigns.device_uid, uid]
               )
    end

    test "an editor loses update access on the interface detail view", %{
      conn: conn,
      socket: socket,
      uid: uid,
      user: user
    } do
      device = socket.assigns.device_uid
      now = DateTime.utc_now(:second)
      group = %{"id" => "traffic-group", "name" => "Traffic", "metrics" => ["ifInOctets", "ifOutOctets"]}

      Repo.insert_all("discovered_interfaces", [
        %{
          device_id: device,
          interface_uid: uid,
          if_name: "Gi0/7",
          if_index: 7,
          timestamp: now,
          available_metrics: hd(socket.assigns.network_interfaces)["available_metrics"]
        }
      ])

      {:ok, initial} =
        InterfaceSettings.upsert(
          device,
          uid,
          %{
            favorited: true,
            metrics_enabled: true,
            metrics_selected: ["ifInOctets"],
            metric_groups: [group],
            internet_egress: false
          },
          scope: Scope.for_user(user)
        )

      snapshot = fn ->
        {:ok, current} = InterfaceSettings.get_by_interface(device, uid, actor: AshTestHelpers.system_actor())

        Map.take(current, [
          :favorited,
          :metrics_enabled,
          :metrics_selected,
          :metric_thresholds,
          :metric_groups,
          :internet_egress
        ])
      end

      before = snapshot.()
      assert before.favorited == initial.favorited

      {:ok, view, _html} = live(log_in_user(conn, user), ~p"/devices/#{device}/interfaces/#{uid}")

      for selector <- [
            "[phx-click=toggle_favorite]",
            "button[phx-click=toggle_metric][phx-value-metric='ifInOctets']",
            "[phx-click=open_metric_modal][phx-value-metric='ifInOctets']",
            "#interface-egress-form",
            "[phx-click=open_group_modal]",
            "[phx-click=delete_group]"
          ] do
        assert has_element?(view, selector)
      end

      render_click(view, "open_metric_modal", %{"metric" => "ifInOctets"})
      assert has_element?(view, "#interface-metric-modal")

      user
      |> Ash.Changeset.for_update(:update_role, %{role: :viewer}, actor: AshTestHelpers.system_actor())
      |> Ash.update!()

      metric_params = %{
        "name" => "ifInOctets",
        "enabled" => "true",
        "threshold_type" => "absolute",
        "comparison" => "gt",
        "value" => "1000"
      }

      group_params = %{
        "id" => "",
        "name" => "New Group",
        "metrics" => %{"ifInOctets" => "true"}
      }

      for {event, params} <- [
            {"save_metric_settings", %{"metric" => metric_params}},
            {"toggle_metric", %{"metric" => "ifOutOctets"}},
            {"toggle_favorite", %{}},
            {"save_egress_settings", %{"egress" => %{"internet_egress" => "true"}}},
            {"open_metric_modal", %{"metric" => "ifInOctets"}},
            {"open_group_modal", %{}},
            {"save_group", %{"group" => group_params}},
            {"delete_group", %{"group_id" => group["id"]}}
          ] do
        assert render_click(view, event, params) =~ "permission"
        assert snapshot.() == before
      end

      for hidden <- [
            "[phx-click=toggle_favorite]",
            "button[phx-click=toggle_metric]",
            "[phx-click=open_metric_modal]",
            "#interface-egress-form",
            "[phx-click=open_group_modal]",
            "[phx-click=delete_group]",
            "#interface-metric-modal",
            "#interface-group-modal"
          ] do
        refute has_element?(view, hidden)
      end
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
