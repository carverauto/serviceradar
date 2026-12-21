defmodule ServiceRadarWebNGWeb.Api.DeviceImportControllerTest do
  use ServiceRadarWebNGWeb.ConnCase, async: false

  import ServiceRadarWebNG.AshTestHelpers,
    only: [admin_user_fixture: 0, viewer_user_fixture: 0]

  alias ServiceRadarWebNG.Auth.Guardian

  @moduletag :web_ng_shared_fixture_db

  setup %{conn: conn} do
    previous_importer = Application.get_env(:serviceradar_web_ng, :device_bulk_importer)
    previous_reconciler = Application.get_env(:serviceradar_web_ng, :device_import_reconciler)
    test_pid = self()

    Application.put_env(:serviceradar_web_ng, :device_bulk_importer, fn _scope, devices, opts ->
      send(test_pid, {:bulk_import_called, devices, opts})
      {:ok, {length(devices), 0}}
    end)

    Application.put_env(:serviceradar_web_ng, :device_import_reconciler, fn ->
      send(test_pid, :reconcile_enqueued)
      {:ok, :enqueued}
    end)

    on_exit(fn ->
      restore_env(:device_bulk_importer, previous_importer)
      restore_env(:device_import_reconciler, previous_reconciler)
    end)

    user = admin_user_fixture()
    {:ok, token, _claims} = Guardian.create_access_token(user)
    conn = Plug.Conn.put_req_header(conn, "authorization", "Bearer #{token}")

    %{conn: conn}
  end

  describe "POST /api/admin/devices/import" do
    test "imports camera/device records and enqueues reconciliation", %{conn: conn} do
      conn =
        post(conn, ~p"/api/admin/devices/import", %{
          "default_partition" => "site-alpha",
          "devices" => [
            %{
              "ip" => "192.0.2.10",
              "hostname" => "cam-lobby-01",
              "name" => "Lobby Entrance Camera",
              "mac" => "02:00:00:00:00:10",
              "vendor_name" => "Axis",
              "model" => "Camera Model A",
              "type" => "IOT",
              "zone" => "site-alpha",
              "tags" => ["vendor=axis", "role=camera"],
              "metadata" => %{"building" => "north"}
            }
          ]
        })

      body = json_response(conn, 200)
      assert body["created"] == 1
      assert body["updated"] == 0
      assert body["failed"] == 0
      assert body["reconcile_enqueued"] == true

      assert_receive {:bulk_import_called, [row], opts}
      assert row.ip == "192.0.2.10"
      assert row.name == "Lobby Entrance Camera"
      assert row.mac == "02:00:00:00:00:10"
      assert row.vendor_name == "Axis"
      assert row.zone == "site-alpha"
      assert row.partition == "site-alpha"
      assert row.metadata["vendor"] == "axis"
      assert row.metadata["building"] == "north"
      assert opts[:default_partition] == "site-alpha"
      assert_receive :reconcile_enqueued
    end

    test "supports dry_run without persisting or reconciling", %{conn: conn} do
      conn =
        post(conn, ~p"/api/admin/devices/import", %{
          "dry_run" => true,
          "cameras" => [
            %{"ip" => "192.0.2.20", "vendor_name" => "Axis"},
            %{"name" => "Missing Address"}
          ]
        })

      body = json_response(conn, 200)
      assert body["dry_run"] == true
      assert body["valid"] == 1
      assert body["invalid"] == 1
      assert body["created"] == 0
      assert body["reconcile_enqueued"] == false
      assert length(body["errors"]) == 1

      refute_receive {:bulk_import_called, _, _}
      refute_receive :reconcile_enqueued
    end

    test "rejects batches over 500 devices", %{conn: conn} do
      oversized = Enum.map(1..501, fn idx -> %{"ip" => "192.0.2.#{rem(idx, 250) + 1}"} end)

      conn = post(conn, ~p"/api/admin/devices/import", %{"devices" => oversized})
      body = json_response(conn, 400)
      assert body["error"] == "invalid_request"
      assert body["message"] =~ "maximum is 500"
    end

    test "rejects viewers without devices.import permission" do
      viewer = viewer_user_fixture()
      {:ok, token, _claims} = Guardian.create_access_token(viewer)

      conn =
        build_conn()
        |> Plug.Conn.put_req_header("authorization", "Bearer #{token}")
        |> post(~p"/api/admin/devices/import", %{
          "devices" => [%{"ip" => "192.0.2.10"}]
        })

      assert conn.status == 403
    end
  end

  defp restore_env(key, nil), do: Application.delete_env(:serviceradar_web_ng, key)
  defp restore_env(key, value), do: Application.put_env(:serviceradar_web_ng, key, value)
end
