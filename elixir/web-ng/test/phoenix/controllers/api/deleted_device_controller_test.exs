defmodule ServiceRadarWebNGWeb.Api.DeletedDeviceControllerTest do
  @moduledoc """
  "Deleted, still seen" over JSON, against the database: the documented shape, status and error
  code of each route, who may call it, and that a stale `reports` value acknowledges nothing.
  Every list read is filtered to a sweep group of the test's own, so rows from another test cannot
  change the result.
  """
  use ServiceRadarWebNGWeb.ConnCase, async: false

  alias ServiceRadar.Inventory.DeletedDeviceSighting
  alias ServiceRadar.Inventory.DeletedDeviceSightings
  alias ServiceRadar.Inventory.Device
  alias ServiceRadar.SweepJobs.SweepGroup
  alias ServiceRadarWebNG.AshTestHelpers
  alias ServiceRadarWebNG.Auth.Guardian

  require Ash.Query

  @moduletag :web_ng_shared_fixture_db

  setup %{conn: conn} do
    group =
      SweepGroup
      |> Ash.Changeset.for_create(:create, %{name: "Sweep #{System.unique_integer([:positive])}"},
        actor: AshTestHelpers.system_actor()
      )
      |> Ash.create!()

    conn = put_req_header(conn, "accept", "application/json")
    %{conn: conn, group: group, operator: log_in_api_user(conn, AshTestHelpers.operator_user_fixture())}
  end

  describe "GET /api/devices/deleted-seen" do
    test "lists a device with every sighting, its observer and the reports to decide on", ctx do
      device = deleted_device!(%{hostname: "old01.example.com"})
      see(device, ctx.group.id, hostname: "new01.example.com", mac: "00:00:5E:00:53:01")

      body = ctx.operator |> get(~p"/api/devices/deleted-seen?#{[sweep_group_id: ctx.group.id]}") |> json_response(200)

      assert %{"total" => 1, "page" => 1, "page_size" => page_size, "data" => [entry]} = body
      assert is_integer(page_size) and page_size > 0
      assert %{"uid" => uid, "hostname" => "old01.example.com", "deleted_by" => "operator@example.com"} = entry
      assert uid == device.uid
      assert entry["address"] == device.ip
      assert is_binary(entry["reports"]) and entry["reports"] != ""
      assert {:ok, _at, 0} = DateTime.from_iso8601(entry["deleted_at"])

      assert [sighting] = entry["sightings"]

      assert %{
               "observer_kind" => "sweep",
               "hostname" => "new01.example.com",
               "other_hostname" => true,
               "other_mac" => true,
               "seen_count" => 1,
               "acknowledged" => false,
               "acknowledged_by" => nil
             } = sighting

      assert sighting["observer"]["name"] == ctx.group.name
      assert sighting["observer"]["target_id"] == ctx.group.id
    end

    test "with kept=true lists the devices kept deleted instead", ctx do
      device = deleted_device!()
      see(device, ctx.group.id)
      reports = reports!(ctx, device)
      ctx.operator |> post(keep_path(device), %{"reports" => reports}) |> json_response(200)

      assert %{"total" => 0, "data" => []} = ctx.operator |> get(list_path(ctx.group)) |> json_response(200)

      assert %{"total" => 1, "data" => [%{"uid" => uid, "sightings" => [%{"acknowledged" => true}]}]} =
               ctx.operator |> get(list_path(ctx.group, kept: true)) |> json_response(200)

      assert uid == device.uid
    end

    test "refuses a malformed filter or page rather than reading with it", ctx do
      for params <- [[sweep_group_id: "bad\0id"], [page: "0"], [page: "two"], [kept: "maybe"]] do
        assert %{"error" => "invalid_params"} =
                 ctx.operator |> get(~p"/api/devices/deleted-seen?#{params}") |> json_response(400)
      end
    end
  end

  test "GET /api/devices/deleted-seen/summary counts open and kept devices", ctx do
    before = ctx.operator |> get(~p"/api/devices/deleted-seen/summary") |> json_response(200)
    assert %{"data" => %{"open" => open, "kept" => kept}} = before

    [seen, kept_device] = for _ <- 1..2, do: deleted_device!()
    for device <- [seen, kept_device], do: see(device, ctx.group.id)
    ctx.operator |> post(keep_path(kept_device), %{"reports" => reports!(ctx, kept_device)}) |> json_response(200)

    assert %{"data" => %{"open" => now_open, "kept" => now_kept}} =
             ctx.operator |> get(~p"/api/devices/deleted-seen/summary") |> json_response(200)

    assert {now_open, now_kept} == {open + 1, kept + 1}
  end

  describe "POST /api/devices/:uid/deleted-seen/keep" do
    test "acknowledges the reports shown, once", ctx do
      device = deleted_device!()
      see(device, ctx.group.id)
      reports = reports!(ctx, device)

      assert %{"data" => %{"uid" => uid}} =
               ctx.operator |> post(keep_path(device), %{"reports" => reports}) |> json_response(200)

      assert uid == device.uid
      assert [%{acknowledged: true}] = sightings(device)

      assert %{"error" => "already_kept"} =
               ctx.operator |> post(keep_path(device), %{"reports" => reports}) |> json_response(409)
    end

    test "acknowledges nothing when something new was reported after the list was read", ctx do
      device = deleted_device!()
      see(device, ctx.group.id, hostname: "seen01.example.com")
      reports = reports!(ctx, device)
      see(device, ctx.group.id, hostname: "seen02.example.com")

      assert %{"error" => "changed"} =
               ctx.operator |> post(keep_path(device), %{"reports" => reports}) |> json_response(409)

      assert [%{acknowledged: false, hostname: "seen02.example.com"}] = sightings(device)
    end

    test "refuses a missing or non-string reports value instead of treating it as unchanged", ctx do
      device = deleted_device!()
      see(device, ctx.group.id)

      for body <- [%{}, %{"reports" => ["a"]}, %{"reports" => 1}] do
        assert %{"error" => "invalid_reports"} = ctx.operator |> post(keep_path(device), body) |> json_response(422)
      end

      assert [%{acknowledged: false}] = sightings(device)
    end

    test "is 404 for a device that is not an operator deletion", ctx do
      live = AshTestHelpers.device_fixture(%{uid: "sr:" <> Ecto.UUID.generate(), ip: free_address()})

      assert %{"error" => "not_deleted"} =
               ctx.operator |> post(keep_path(live), %{"reports" => "x"}) |> json_response(404)
    end

    test "is 404 for a device that does not exist, for every decision", ctx do
      missing = %{uid: "sr:" <> Ecto.UUID.generate()}

      for {path, body} <- [
            {keep_path(missing), %{"reports" => "x"}},
            {add_path(missing), %{"reports" => "x", "address" => "2001:db8::1"}},
            {restore_path(missing), %{}}
          ] do
        assert %{"error" => "not_deleted"} = ctx.operator |> post(path, body) |> json_response(404)
      end
    end
  end

  describe "POST /api/devices/:uid/deleted-seen/add-as-new" do
    test "creates a separate device at the reported address and leaves the deletion", ctx do
      device = deleted_device!()
      see(device, ctx.group.id, hostname: "replacement.example.com")
      reports = reports!(ctx, device)

      body = %{"address" => device.ip, "reports" => reports}
      assert %{"data" => data} = ctx.operator |> post(add_path(device), body) |> json_response(201)

      assert %{"address" => address, "deleted_uid" => deleted_uid, "uid" => new_uid} = data
      assert {address, deleted_uid} == {device.ip, device.uid}
      assert new_uid != device.uid
      assert {:ok, %Device{deleted_at: nil, hostname: "replacement.example.com"}} = get_device(new_uid)
      assert deleted?(device)
      assert [%{acknowledged: true}] = sightings(device)
    end

    test "refuses an address the device was not seen at", ctx do
      device = deleted_device!()
      see(device, ctx.group.id)
      body = %{"address" => "2001:db8:ffff::1", "reports" => reports!(ctx, device)}

      assert %{"error" => "unknown_address"} = ctx.operator |> post(add_path(device), body) |> json_response(422)
      assert [%{acknowledged: false}] = sightings(device)
    end

    test "refuses an address a live device already holds", ctx do
      device = deleted_device!()
      address = free_address()
      AshTestHelpers.device_fixture(%{uid: "sr:" <> Ecto.UUID.generate(), ip: address, partition: device.partition})
      see(device, ctx.group.id, address: address)
      body = %{"address" => address, "reports" => reports!(ctx, device)}

      assert %{"error" => "address_in_use"} = ctx.operator |> post(add_path(device), body) |> json_response(409)
      assert [%{acknowledged: false}] = sightings(device)
    end
  end

  describe "POST /api/devices/:uid/deleted-seen/restore" do
    test "restores the device and clears its sightings; a second request is 404", ctx do
      device = deleted_device!()
      see(device, ctx.group.id)

      assert %{"data" => %{"uid" => uid}} = ctx.operator |> post(restore_path(device)) |> json_response(200)
      assert uid == device.uid
      refute deleted?(device)
      assert [] == sightings(device)

      assert %{"error" => "not_deleted"} = ctx.operator |> post(restore_path(device)) |> json_response(404)
    end

    test "does not restore a device deleted for a reason other than an operator's", ctx do
      device = AshTestHelpers.device_fixture(%{uid: "sr:" <> Ecto.UUID.generate(), ip: free_address()})
      {:ok, _} = Device.soft_delete(device, "stale", "system", actor: AshTestHelpers.system_actor())

      assert %{"error" => "not_deleted"} = ctx.operator |> post(restore_path(device)) |> json_response(404)
      assert deleted?(device)
    end
  end

  test "a viewer reads the list, and every decision is refused", ctx do
    device = deleted_device!()
    see(device, ctx.group.id)
    viewer = log_in_api_user(ctx.conn, AshTestHelpers.viewer_user_fixture())
    reports = reports!(%{ctx | operator: viewer}, device)

    for {path, body} <- [
          {keep_path(device), %{"reports" => reports}},
          {add_path(device), %{"address" => device.ip, "reports" => reports}},
          {restore_path(device), %{}}
        ] do
      assert %{"error" => "forbidden"} = viewer |> post(path, body) |> json_response(403)
    end

    assert deleted?(device)
    assert [%{acknowledged: false}] = sightings(device)
  end

  test "a narrow-scoped CLI token is refused", ctx do
    {:ok, token, _claims} =
      Guardian.encode_and_sign(AshTestHelpers.admin_user_fixture(), %{"typ" => "api", "scopes" => ["dashboard.publish"]},
        token_type: "api"
      )

    conn = put_req_header(ctx.conn, "authorization", "Bearer #{token}")

    assert conn |> get(list_path(ctx.group)) |> json_response(403)
    assert conn |> get(~p"/api/devices/deleted-seen/summary") |> json_response(403)
  end

  test "requires authentication", ctx do
    assert ctx.conn |> get(list_path(ctx.group)) |> json_response(401)
  end

  defp list_path(group, opts \\ []) do
    params = if opts[:kept], do: [sweep_group_id: group.id, kept: "true"], else: [sweep_group_id: group.id]
    ~p"/api/devices/deleted-seen?#{params}"
  end

  defp keep_path(device), do: ~p"/api/devices/#{device.uid}/deleted-seen/keep"
  defp add_path(device), do: ~p"/api/devices/#{device.uid}/deleted-seen/add-as-new"
  defp restore_path(device), do: ~p"/api/devices/#{device.uid}/deleted-seen/restore"

  defp reports!(ctx, device) do
    %{"data" => entries} = ctx.operator |> get(list_path(ctx.group)) |> json_response(200)
    entries |> Enum.find(&(&1["uid"] == device.uid)) |> Map.fetch!("reports")
  end

  defp deleted_device!(attrs \\ %{}) do
    device =
      %{uid: "sr:" <> Ecto.UUID.generate(), ip: free_address()}
      |> Map.merge(attrs)
      |> AshTestHelpers.device_fixture()

    {:ok, _deleted} =
      Device.soft_delete(device, "ui_delete", "operator@example.com", actor: AshTestHelpers.system_actor())

    device
  end

  # One address per device, from the documentation prefix and in canonical form.
  defp free_address do
    n = System.unique_integer([:positive])
    "2001:db8::#{hextet(div(n, 65_535))}:#{hextet(n)}"
  end

  defp hextet(n), do: (rem(n, 65_535) + 1) |> Integer.to_string(16) |> String.downcase()

  defp see(device, group_id, reported \\ []) do
    :ok =
      DeletedDeviceSightings.record(:sweep, [
        Map.merge(%{device_uid: device.uid, observer_ref: group_id, address: device.ip}, Map.new(reported))
      ])
  end

  defp sightings(device) do
    DeletedDeviceSighting
    |> Ash.Query.filter(device_uid == ^device.uid)
    |> Ash.read!(actor: AshTestHelpers.system_actor())
  end

  defp get_device(uid), do: Device.get_by_uid(uid, false, actor: AshTestHelpers.system_actor())

  defp deleted?(device) do
    {:ok, found} = Device.get_by_uid(device.uid, true, actor: AshTestHelpers.system_actor())
    not is_nil(found.deleted_at)
  end
end
