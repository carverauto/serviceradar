defmodule ServiceRadarWebNGWeb.Api.DeviceImportControllerTest do
  use ServiceRadarWebNGWeb.ConnCase, async: false

  import ServiceRadarWebNG.AshTestHelpers,
    only: [admin_user_fixture: 0, viewer_user_fixture: 0]

  alias ServiceRadarWebNG.Auth.Guardian

  @moduletag :web_ng_shared_fixture_db

  setup %{conn: conn} do
    previous_importer = Application.get_env(:serviceradar_web_ng, :device_bulk_importer)
    previous_reconciler = Application.get_env(:serviceradar_web_ng, :device_import_reconciler)
    previous_previewer = Application.get_env(:serviceradar_web_ng, :device_import_credential_previewer)
    test_pid = self()

    Application.put_env(:serviceradar_web_ng, :device_bulk_importer, fn _scope, devices, opts ->
      send(test_pid, {:bulk_import_called, devices, opts})
      {:ok, %{created: length(devices), updated: 0, failed: 0, errors: [], persisted: devices}}
    end)

    Application.put_env(:serviceradar_web_ng, :device_import_reconciler, fn ->
      send(test_pid, :reconcile_enqueued)
      {:ok, :enqueued}
    end)

    Application.put_env(:serviceradar_web_ng, :device_import_credential_previewer, fn _scope, devices, _opts ->
      send(test_pid, {:credential_preview_called, devices})

      {:ok,
       %{
         authorized: true,
         total_devices: length(devices),
         matched_device_count: length(devices),
         unmatched_device_count: 0,
         matched_rules: [
           %{
             id: "rule-axis-alpha",
             name: "Site Alpha Axis",
             provider: "axis",
             purpose: "camera_inventory",
             target_query: "in:devices tags.vendor:axis",
             scope_type: "agent",
             scope_value: "agent-alpha",
             priority: 10,
             matched_count: length(devices)
           }
         ],
         suggested_target_query: "in:devices tags.vendor:axis",
         suggested_provider: "axis",
         new_rule_path: "/settings/networks/credentials/new?provider=axis&target_query=in%3Adevices+tags.vendor%3Aaxis"
       }}
    end)

    on_exit(fn ->
      restore_env(:device_bulk_importer, previous_importer)
      restore_env(:device_import_reconciler, previous_reconciler)
      restore_env(:device_import_credential_previewer, previous_previewer)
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
              "device_groups" => "North/Gate|West",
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

      assert [%{"id" => "rule-axis-alpha", "provider" => "axis", "matched_count" => 1}] =
               body["matching_credential_rules"]

      refute Map.has_key?(body, "suggested_target_query")

      assert_receive {:bulk_import_called, [row], opts}
      assert row.ip == "192.0.2.10"
      assert row.name == "Lobby Entrance Camera"
      assert row.mac == "02:00:00:00:00:10"
      assert row.vendor_name == "Axis"
      assert row.zone == "site-alpha"
      assert row.device_groups == "North/Gate|West"
      assert row.partition == "site-alpha"
      assert row.metadata["vendor"] == "axis"
      assert row.metadata["building"] == "north"
      assert opts[:default_partition] == "site-alpha"
      assert_receive :reconcile_enqueued
    end

    test "reads a JSON document over the ordinary body cap", %{conn: conn} do
      document = %{
        "dry_run" => true,
        "devices" => [%{"ip" => "192.0.2.21", "metadata" => %{"note" => String.duplicate("a", 1_048_576)}}]
      }

      conn =
        conn
        |> Plug.Conn.put_req_header("content-type", "application/json")
        |> post(~p"/api/admin/devices/import", Jason.encode!(document))

      assert %{"dry_run" => true, "valid" => 1, "invalid" => 0} = json_response(conn, 200)
    end

    test "supports dry_run without persisting or reconciling", %{conn: conn} do
      missing = "missing-#{System.unique_integer([:positive])}"

      conn =
        post(conn, ~p"/api/admin/devices/import", %{
          "dry_run" => true,
          "devices" => [
            %{"ip" => "192.0.2.20", "vendor_name" => "Axis", "device_groups" => missing},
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
      assert [error] = body["group_errors"]
      assert error =~ "no such group: #{missing}"

      refute_receive {:bulk_import_called, _, _}
      refute_receive :reconcile_enqueued
    end

    test "reports malformed rows by index and keeps their valid siblings", %{conn: conn} do
      conn =
        post(conn, ~p"/api/admin/devices/import", %{
          "dry_run" => true,
          "devices" => [
            %{"ip" => "192.0.2.21"},
            %{"ip" => "192.0.2.22", "name" => 42},
            %{"ip" => "192.0.2.999"},
            %{"ip" => "192.0.2.23", "mac" => "not-a-mac"},
            %{"ip" => "192.0.2.24", "tags" => [%{"vendor" => "axis"}]},
            %{"ip" => "192.0.2.25", "tags" => %{"vendor" => "axis"}},
            %{"ip" => "2001:db8::25", "mac" => "02-00-00-00-00-25"}
          ]
        })

      body = json_response(conn, 200)
      assert body["valid"] == 2
      assert body["invalid"] == 5

      assert Enum.map(body["errors"], &(&1 |> String.split(":") |> hd())) ==
               ["Item 2", "Item 3", "Item 4", "Item 5", "Item 6"]

      refute_receive {:bulk_import_called, _, _}
    end

    test "rejects more hostname-only devices than the importer resolves per request", %{conn: conn} do
      devices = Enum.map(1..101, fn idx -> %{"hostname" => "cam-#{idx}.example.com"} end)

      conn = post(conn, ~p"/api/admin/devices/import", %{"dry_run" => true, "devices" => devices})
      body = json_response(conn, 400)
      assert body["error"] == "invalid_request"
      assert body["message"] =~ "maximum is 100"
      refute_receive {:bulk_import_called, _, _}
    end

    test "enqueues requested reconciliation even when every row in the request fails", %{conn: conn} do
      conn =
        post(conn, ~p"/api/admin/devices/import", %{
          "reconcile" => true,
          "devices" => [%{"name" => "Missing Address"}]
        })

      body = json_response(conn, 422)
      assert body["created"] == 0
      assert body["failed"] == 1
      assert body["reconcile_enqueued"] == true
      refute_receive {:bulk_import_called, _, _}
      assert_receive :reconcile_enqueued
    end

    test "does not reconcile when the request does not ask for it", %{conn: conn} do
      conn =
        post(conn, ~p"/api/admin/devices/import", %{
          "reconcile" => false,
          "devices" => [%{"ip" => "192.0.2.26"}]
        })

      body = json_response(conn, 200)
      assert body["created"] == 1
      assert body["reconcile_enqueued"] == false
      refute_receive :reconcile_enqueued
    end

    test "rejects batches over 500 devices", %{conn: conn} do
      oversized = Enum.map(1..501, fn idx -> %{"ip" => "192.0.2.#{rem(idx, 250) + 1}"} end)

      conn = post(conn, ~p"/api/admin/devices/import", %{"devices" => oversized})
      body = json_response(conn, 400)
      assert body["error"] == "invalid_request"
      assert body["message"] =~ "maximum is 500"
    end

    test "evaluates credential rules against the rows the import persisted, not the rows it rejected", %{conn: conn} do
      persisted = %{uid: "sr:persisted-camera", ip: "192.0.2.41", tags: %{"vendor" => "axis", "site" => "site-alpha"}}

      Application.put_env(:serviceradar_web_ng, :device_bulk_importer, fn _scope, _devices, _opts ->
        {:ok, %{created: 0, updated: 1, failed: 1, errors: ["Row 2: synthetic write failure"], persisted: [persisted]}}
      end)

      Application.put_env(:serviceradar_web_ng, :device_import_credential_previewer, fn _scope, devices, _opts ->
        send(self(), {:credential_preview_called, devices})

        {:ok,
         %{
           authorized: true,
           total_devices: length(devices),
           matched_device_count: 0,
           unmatched_device_count: length(devices),
           matched_rules: [],
           suggested_target_query: "in:devices tags.vendor:axis tags.site:site-alpha"
         }}
      end)

      conn =
        post(conn, ~p"/api/admin/devices/import", %{
          "reconcile" => false,
          "devices" => [%{"ip" => "192.0.2.41"}, %{"ip" => "192.0.2.42"}]
        })

      body = json_response(conn, 200)
      assert body["updated"] == 1
      assert body["failed"] == 1
      assert body["matching_credential_rules"] == []
      assert body["suggested_target_query"] == "in:devices tags.vendor:axis tags.site:site-alpha"
      assert_receive {:credential_preview_called, [^persisted]}
    end

    test "omits matching_credential_rules when previewer marks caller unauthorized", %{conn: conn} do
      Application.put_env(:serviceradar_web_ng, :device_import_credential_previewer, fn _scope, _devices, _opts ->
        {:ok, %{authorized: false, matched_rules: [], suggested_target_query: "in:devices"}}
      end)

      conn =
        post(conn, ~p"/api/admin/devices/import", %{
          "dry_run" => true,
          "devices" => [%{"ip" => "192.0.2.35", "vendor_name" => "Axis"}]
        })

      body = json_response(conn, 200)
      assert body["valid"] == 1
      refute Map.has_key?(body, "matching_credential_rules")
      refute Map.has_key?(body, "suggested_target_query")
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
