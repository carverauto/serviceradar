defmodule ServiceRadarWebNGWeb.DeviceLive.DeviceGroupScopeLiveTest do
  @moduledoc """
  Device group scope in the device UI:

    * the device list's bulk Groups action adds and removes memberships, and
      only for holders of `devices.groups.assign`, judged on current authority
      rather than the permissions the open page was mounted with;
    * an all-matching selection belongs to the query it was counted for: a
      refresh keeps it, a changed query or Clear selection drops it before any
      bulk action runs;
    * the CSV import's `device_groups` column adds each row's device to the
      groups it names (paths matched case-insensitively);
    * a user whose write access comes from a device group grant sees Edit on
      devices in their groups, and a disabled Edit with the reason elsewhere.
  """

  # Device group writes flush the shared RBAC cache, so stay serial.
  use ServiceRadarWebNGWeb.ConnCase, async: false

  import Ecto.Query
  import Phoenix.LiveViewTest

  alias Phoenix.LiveView.Socket
  alias ServiceRadar.Identity.DeviceGroupGrant
  alias ServiceRadar.Identity.RBAC
  alias ServiceRadar.Identity.UserGroup
  alias ServiceRadar.Identity.UserGroupMembership
  alias ServiceRadar.Inventory.Device
  alias ServiceRadar.Inventory.DeviceGroup
  alias ServiceRadar.Inventory.DeviceGroupMembership
  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNG.AshTestHelpers
  alias ServiceRadarWebNG.Devices.BulkDeviceImporter
  alias ServiceRadarWebNG.Devices.BulkDeviceImportWorker
  alias ServiceRadarWebNG.Repo
  alias ServiceRadarWebNGWeb.DeviceLive.IndexCsvImport
  alias ServiceRadarWebNGWeb.DeviceLive.IndexEvents

  require Ash.Query

  @moduletag :web_ng_shared_fixture_db

  @boundary %{privilege_boundary_owned: true}

  setup do
    on_exit(&RBAC.invalidate_all_caches/0)
    marker = "dgs-#{System.unique_integer([:positive])}"
    %{marker: marker, system: AshTestHelpers.system_actor()}
  end

  describe "bulk Groups action" do
    test "adds the selected devices to a group, then removes them", %{marker: marker, system: system} do
      group = group!(system, "#{marker}-site")
      uids = for n <- 1..2, do: device!("#{marker}-#{n}").uid
      operator = AshTestHelpers.operator_user_fixture()
      socket = socket_for(uids, operator, ["devices.view", "devices.groups.assign"])

      {:noreply, socket} =
        IndexEvents.handle_event("apply_bulk_groups", %{"groups" => %{"group_id" => group.id, "mode" => "add"}}, socket)

      assert socket.assigns.flash["info"] =~ "2 membership(s) added"
      assert member_uids(group, system) == Enum.sort(uids)

      {:noreply, socket} =
        IndexEvents.handle_event(
          "apply_bulk_groups",
          %{"groups" => %{"group_id" => group.id, "mode" => "remove"}},
          socket_for(uids, operator, ["devices.view", "devices.groups.assign"])
        )

      assert socket.assigns.flash["info"] =~ "2 removed"
      assert member_uids(group, system) == []
    end

    test "is refused without devices.groups.assign, even with devices.update", %{marker: marker, system: system} do
      group = group!(system, "#{marker}-site")
      uid = device!("#{marker}-1").uid
      viewer = AshTestHelpers.viewer_user_fixture()
      socket = socket_for([uid], viewer, ["devices.view", "devices.update", "devices.bulk_edit"])

      {:noreply, opened} = IndexEvents.handle_event("open_bulk_groups_modal", %{}, socket)
      refute opened.assigns[:show_bulk_groups_modal]
      assert opened.assigns.flash["error"] =~ "not authorized"

      {:noreply, applied} =
        IndexEvents.handle_event("apply_bulk_groups", %{"groups" => %{"group_id" => group.id, "mode" => "add"}}, socket)

      assert applied.assigns.flash["error"] =~ "not authorized"
      assert member_uids(group, system) == []
    end

    test "is refused once devices.groups.assign is revoked, though the open page still holds it", %{
      marker: marker,
      system: system
    } do
      group = group!(system, "#{marker}-site")
      uid = device!("#{marker}-1").uid
      user = AshTestHelpers.operator_user_fixture()
      socket = socket_for([uid], user, ["devices.view", "devices.groups.assign"])

      user
      |> Ash.Changeset.for_update(:update_role, %{role: :viewer}, actor: system)
      |> Ash.update!()

      {:noreply, applied} =
        IndexEvents.handle_event("apply_bulk_groups", %{"groups" => %{"group_id" => group.id, "mode" => "add"}}, socket)

      assert applied.assigns.flash["error"] =~ "not authorized"
      assert member_uids(group, system) == []
    end

    test "is refused when all matching devices are selected but their count is unknown", %{
      marker: marker,
      system: system
    } do
      group = group!(system, "#{marker}-site")
      device!("#{marker}-1")
      operator = AshTestHelpers.operator_user_fixture()

      socket =
        []
        |> socket_for(operator, ["devices.view", "devices.groups.assign"])
        |> Phoenix.Component.assign(select_all_matching: true, total_matching_count: nil)

      {:noreply, opened} = IndexEvents.handle_event("open_bulk_groups_modal", %{}, socket)
      refute opened.assigns[:show_bulk_groups_modal]
      assert opened.assigns.flash["error"] =~ "Unable to determine selection size"

      {:noreply, applied} =
        IndexEvents.handle_event("apply_bulk_groups", %{"groups" => %{"group_id" => group.id, "mode" => "add"}}, socket)

      assert applied.assigns.flash["error"] =~ "Unable to determine selection size"
      assert member_uids(group, system) == []
    end
  end

  describe "all-matching selection" do
    test "survives a refresh of the same query and is dropped when the query changes", %{
      conn: conn,
      marker: marker,
      system: system
    } do
      group = group!(system, "#{marker}-site")
      selected = device!("#{marker}-a")
      other = device!("#{marker}-b")
      conn = log_in_user(conn, AshTestHelpers.admin_user_fixture())
      filtered = devices_path(selected.hostname)

      {:ok, view, _html} = live(conn, filtered)
      render_click(view, "toggle_select_all_matching")
      assert render_async(view, 10_000) =~ "All 1 matching device(s) selected"

      send(view.pid, :refresh_devices_from_pubsub)
      assert render_async(view, 10_000) =~ "All 1 matching device(s) selected"
      render_patch(view, filtered)
      assert render_async(view, 10_000) =~ "All 1 matching device(s) selected"

      render_patch(view, devices_path(other.hostname))
      refute render(view) =~ "matching device(s) selected"

      assert render_click(view, "apply_bulk_groups", %{
               "groups" => %{"group_id" => group.id, "mode" => "add"}
             }) =~ "Select at least one device first."

      assert render_click(view, "confirm_bulk_delete") =~ "Select at least one device first."

      assert member_uids(group, system) == []
      assert {:ok, %{deleted_at: nil}} = Ash.get(Device, other.uid, actor: system)
      assert {:ok, %{deleted_at: nil}} = Ash.get(Device, selected.uid, actor: system)
    end

    test "Clear selection drops it before any bulk action runs", %{conn: conn, marker: marker, system: system} do
      group = group!(system, "#{marker}-site")
      selected = device!("#{marker}-a")
      conn = log_in_user(conn, AshTestHelpers.admin_user_fixture())

      {:ok, view, _html} = live(conn, devices_path(selected.hostname))
      render_click(view, "toggle_select_all_matching")
      assert render(view) =~ "All 1 matching device(s) selected"

      render_click(view, "clear_selection")
      refute render(view) =~ "matching device(s) selected"

      assert render_click(view, "apply_bulk_groups", %{
               "groups" => %{"group_id" => group.id, "mode" => "add"}
             }) =~ "Select at least one device first."

      assert render_click(view, "confirm_bulk_delete") =~ "Select at least one device first."

      assert member_uids(group, system) == []
      assert {:ok, %{deleted_at: nil}} = Ash.get(Device, selected.uid, actor: system)
    end
  end

  describe "CSV import device_groups column" do
    test "adds each row's device to its named groups and reports a missing path", %{
      marker: marker,
      system: system
    } do
      region = group!(system, "#{marker}-region")
      site = group!(system, "#{marker}-site", region.id)
      cameras = group!(system, "#{marker}-cameras")

      csv = """
      ip,hostname,partition,device_groups
      192.0.2.10,#{marker}-a.example.com,#{marker},"#{String.upcase(marker)}-REGION / #{marker}-site; #{marker}-cameras"
      192.0.2.11,#{marker}-b.example.com,#{marker},#{marker}-nowhere
      """

      {:ok, devices, []} = csv |> csv_file!() |> IndexCsvImport.parse_csv_file()
      scope = Scope.for_user(AshTestHelpers.admin_user_fixture())

      assert {:ok, %{created: 2, errors: [], group_errors: [error]}} =
               BulkDeviceImporter.import_chunks(scope, devices, reconcile: false)

      assert error =~ "no such group: #{marker}-nowhere"

      [uid_a] = uids_for_hostname("#{marker}-a.example.com")
      assert member_uids(site, system) == [uid_a]
      assert member_uids(cameras, system) == [uid_a]
      assert member_uids(region, system) == []
    end

    test "the worker reloads the importer and assigns serialized paths", %{marker: marker, system: system} do
      group = group!(system, marker)
      user = AshTestHelpers.admin_user_fixture()
      row = %{hostname: "#{marker}.example.com", ip: "192.0.2.42", partition: marker, device_groups: [marker]}
      unknown = %{row | hostname: "#{marker}-other.example.com", ip: "192.0.2.43", device_groups: ["#{marker}-missing"]}

      args =
        BulkDeviceImportWorker.build_job_args(marker, [row, unknown], requested_by_user_id: user.id, reconcile: false)

      assert [%{"device_groups" => [^marker]}, _] = args["devices"]

      pid = self()
      assert :ok = BulkDeviceImportWorker.perform_args(args, broadcast_fn: fn _, event -> send(pid, event) end)
      assert_received {:bulk_device_import_completed, ^marker, %{created: 2, failed: 0, group_errors: [error]}}
      assert error =~ "no such group: #{marker}-missing"
      assert [uid] = uids_for_hostname(row.hostname)
      assert member_uids(group, system) == [uid]
    end

    test "a restricted scope imports devices without assigning groups", %{marker: marker, system: system} do
      group = group!(system, marker)

      scope =
        Scope.for_user(AshTestHelpers.admin_user_fixture(),
          permissions: MapSet.new(["devices.view", "devices.import", "devices.create"])
        )

      row = %{hostname: "#{marker}.example.com", ip: "192.0.2.44", partition: marker, device_groups: [marker]}

      assert {:ok, %{created: 1, failed: 0, group_errors: [error]}} =
               BulkDeviceImporter.import_chunks(scope, [row], reconcile: false)

      assert error =~ "not authorized"
      assert [_] = uids_for_hostname(row.hostname)
      assert member_uids(group, system) == []
    end

    test "dry runs validate paths across chunks without writing", %{marker: marker, system: system} do
      group = group!(system, marker)
      scope = Scope.for_user(AshTestHelpers.admin_user_fixture())
      row = %{hostname: "#{marker}.example.com", ip: "192.0.2.45", partition: marker, device_groups: [marker]}
      unknown = %{row | device_groups: ["#{marker}-missing"]}

      assert {:ok, %{created: 0, failed: 0, group_failed: 2, group_errors: [error, overflow]}} =
               BulkDeviceImporter.import_chunks(scope, [row, unknown, unknown],
                 dry_run: true,
                 chunk_size: 1,
                 max_reported_errors: 1
               )

      assert error =~ "no such group: #{marker}-missing"
      assert overflow == "... and 1 more error(s)"
      assert uids_for_hostname(row.hostname) == []
      assert member_uids(group, system) == []
    end
  end

  describe "device page Edit for a grant-scoped user" do
    test "is enabled inside the granted group and disabled with the reason outside it", %{
      conn: conn,
      marker: marker,
      system: system
    } do
      granted = group!(system, "#{marker}-granted")
      inside = device!("#{marker}-inside")
      outside = device!("#{marker}-outside")
      assign!(system, [inside.uid], granted.id)

      user = AshTestHelpers.viewer_user_fixture()
      grant!(system, marker, user, granted, ["devices.update"])
      conn = log_in_user(conn, user)

      view = loaded_device_page(conn, inside)
      assert has_element?(view, "button[phx-click='toggle_edit']")
      refute has_element?(view, "#device-edit-disabled")

      view = loaded_device_page(conn, outside)
      refute has_element?(view, "button[phx-click='toggle_edit']")

      assert view |> element("#device-edit-disabled-reason") |> render() =~
               "outside the device groups your user groups may edit"
    end

    test "a viewer with no grants sees no Edit control at all", %{conn: conn, marker: marker} do
      device = device!("#{marker}-plain")
      conn = log_in_user(conn, AshTestHelpers.viewer_user_fixture())

      view = loaded_device_page(conn, device)
      refute has_element?(view, "#device-edit-disabled")
      refute has_element?(view, "button[phx-click='toggle_edit']")
    end
  end

  # The device row loads after the connected mount; wait until its hostname
  # renders, so a refute below cannot pass on a page that never loaded.
  defp loaded_device_page(conn, device) do
    {:ok, view, _html} = live(conn, ~p"/devices/#{device.uid}")
    deadline = System.monotonic_time(:millisecond) + 5_000
    await_hostname(view, device.hostname, deadline)
    view
  end

  defp await_hostname(view, hostname, deadline) do
    cond do
      render(view) =~ hostname ->
        :ok

      System.monotonic_time(:millisecond) > deadline ->
        flunk("device page never rendered #{hostname}")

      true ->
        Process.sleep(50)
        await_hostname(view, hostname, deadline)
    end
  end

  defp socket_for(uids, user, permissions) do
    scope = Scope.for_user(user, permissions: MapSet.new(permissions))

    %Socket{
      assigns: %{
        __changed__: %{},
        current_scope: scope,
        srql: %{query: ""},
        selected_devices: MapSet.new(uids),
        select_all_matching: false,
        total_matching_count: nil,
        flash: %{}
      }
    }
  end

  defp devices_path(hostname), do: ~p"/devices?#{%{q: "in:devices hostname:#{hostname}"}}"

  defp member_uids(group, system) do
    DeviceGroupMembership
    |> Ash.Query.filter(device_group_id == ^group.id)
    |> Ash.read!(actor: system)
    |> Enum.map(& &1.device_uid)
    |> Enum.sort()
  end

  defp device!(name), do: AshTestHelpers.device_fixture(%{hostname: "#{name}.example.com"})

  defp group!(system, name, parent_id \\ nil) do
    DeviceGroup
    |> Ash.Changeset.for_create(:create, %{name: name, parent_id: parent_id}, actor: system)
    |> Ash.create!()
  end

  defp csv_file!(content) do
    path = Path.join(System.tmp_dir!(), "device-groups-import-#{System.unique_integer([:positive])}.csv")
    on_exit(fn -> File.rm(path) end)
    File.write!(path, content)
    path
  end

  defp uids_for_hostname(hostname) do
    Repo.all(from(d in "ocsf_devices", where: d.hostname == ^hostname, select: d.uid))
  end

  defp assign!(system, uids, group_id) do
    {:ok, _} =
      Device
      |> Ash.ActionInput.for_action(:assign_to_group, %{device_uids: uids, add_group_ids: [group_id]}, actor: system)
      |> Ash.run_action()
  end

  # The grant boundary owns its transaction, so inside the sandbox the grant is
  # written directly and the member's cache refreshed by hand.
  defp grant!(system, marker, user, device_group, permissions) do
    {:ok, user_group} = UserGroup.create_group(%{name: "#{marker}-group"}, actor: system)

    UserGroupMembership
    |> Ash.Changeset.for_create(:create_manual, %{user_id: user.id, group_id: user_group.id},
      actor: system,
      context: @boundary
    )
    |> Ash.create!(actor: system)

    DeviceGroupGrant
    |> Ash.Changeset.for_create(
      :create,
      %{user_group_id: user_group.id, device_group_id: device_group.id, permissions: permissions},
      actor: system,
      context: @boundary
    )
    |> Ash.create!()

    RBAC.invalidate_user_cache(user.id)
  end
end
