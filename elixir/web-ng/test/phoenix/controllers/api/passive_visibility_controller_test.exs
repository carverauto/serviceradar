defmodule ServiceRadarWebNGWeb.Api.PassiveVisibilityControllerTest do
  use ExUnit.Case, async: false

  import Phoenix.ConnTest, only: [build_conn: 0, json_response: 2]
  import Plug.Conn, only: [assign: 3]

  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNGWeb.Api.PassiveVisibilityController

  @moduletag :db_free

  defmodule FakePassiveVisibilityService do
    @moduledoc false

    def summary(_scope, opts) do
      send(self(), {:called, :summary, opts})

      {:ok,
       %{
         "partition" => opts[:partition] || "default",
         "total_devices" => 12,
         "observed_by_netprobe_count" => 8,
         "payload" => "must-be-redacted"
       }}
    end

    def protocols(_scope, opts) do
      send(self(), {:called, :protocols, opts})

      {:ok,
       %{
         "items" => [
           %{
             "protocol" => "gnmi.candidate",
             "category" => "management",
             "device_count" => 3,
             "drilldown_query" => "in:devices dpi_protocol:gnmi.candidate",
             "dns_query" => "secret.internal.example"
           }
         ],
         "pagination" => %{"limit" => opts[:limit], "offset" => opts[:offset], "total" => 1, "has_more" => false}
       }}
    end

    def classification(_scope, opts) do
      send(self(), {:called, :classification, opts})
      {:ok, %{"partition" => opts[:partition] || "default", "classified_count" => 7, "unclassified_count" => 5}}
    end

    def fingerprints(_scope, opts) do
      send(self(), {:called, :fingerprints, opts})

      {:ok,
       %{
         "items" => [],
         "pagination" => %{"limit" => opts[:limit], "offset" => opts[:offset], "total" => 0, "has_more" => false}
       }}
    end

    def sensors(_scope, opts) do
      send(self(), {:called, :sensors, opts})

      base = %{"agent_id" => "agent-pve-01", "observed_device_count" => 5}

      item =
        if opts[:include_profiles] do
          Map.put(base, "profiles", [%{"name" => "bridge-profile", "capture_mode" => "hypervisor_bridge"}])
        else
          base
        end

      {:ok, %{"items" => [item], "guidance" => %{"hypervisor_bridge" => "attach to vmbr0"}}}
    end

    def changes(_scope, opts) do
      send(self(), {:called, :changes, opts})

      {:ok,
       %{
         "items" => [],
         "pagination" => %{"limit" => opts[:limit], "offset" => opts[:offset], "total" => 0, "has_more" => false}
       }}
    end

    def device_visibility(_scope, "missing-device", _opts), do: {:error, :not_found}

    def device_visibility(_scope, uid, opts) do
      send(self(), {:called, :device_visibility, uid, opts})

      {:ok,
       %{
         "device_uid" => uid,
         "partition" => opts[:partition] || "default",
         "uri" => "/secret/path?token=123",
         "cmdline" => "ssh -i /root/.ssh/id_rsa host"
       }}
    end
  end

  setup do
    original = Application.get_env(:serviceradar_web_ng, :passive_visibility_service)
    Application.put_env(:serviceradar_web_ng, :passive_visibility_service, FakePassiveVisibilityService)

    on_exit(fn ->
      if is_nil(original),
        do: Application.delete_env(:serviceradar_web_ng, :passive_visibility_service),
        else: Application.put_env(:serviceradar_web_ng, :passive_visibility_service, original)
    end)

    :ok
  end

  describe "RBAC enforcement" do
    test "returns 401 when unauthenticated" do
      conn = PassiveVisibilityController.summary(build_conn(), %{})
      assert %{"error" => "unauthorized"} = json_response(conn, 401)
    end

    test "returns 403 on all endpoints when caller lacks devices.view without calling the service" do
      scope = scope_with_permissions(["visibility_profiles:read"])

      for {action, params} <- [
            {:summary, %{}},
            {:protocols, %{}},
            {:classification, %{}},
            {:fingerprints, %{}},
            {:sensors, %{}},
            {:changes, %{}},
            {:device_visibility, %{"uid" => "dev-synthetic-01"}}
          ] do
        conn =
          build_conn()
          |> assign(:current_scope, scope)
          |> then(&apply(PassiveVisibilityController, action, [&1, params]))

        assert %{"error" => _} = json_response(conn, 403)
      end

      refute_received {:called, _, _}
      refute_received {:called, _, _, _}
    end

    test "gates profile bindings on /sensors behind visibility_profiles:read" do
      viewer_only = scope_with_permissions(["devices.view"])

      conn_without =
        build_conn()
        |> assign(:current_scope, viewer_only)
        |> PassiveVisibilityController.sensors(%{})

      assert %{"data" => %{"items" => [sensor_without]}} = json_response(conn_without, 200)
      refute Map.has_key?(sensor_without, "profiles")
      assert_received {:called, :sensors, opts_without}
      assert opts_without[:include_profiles] == false

      with_profiles = scope_with_permissions(["devices.view", "visibility_profiles:read"])

      conn_with =
        build_conn()
        |> assign(:current_scope, with_profiles)
        |> PassiveVisibilityController.sensors(%{})

      assert %{"data" => %{"items" => [sensor_with]}} = json_response(conn_with, 200)
      assert [%{"name" => "bridge-profile"}] = sensor_with["profiles"]
      assert_received {:called, :sensors, opts_with}
      assert opts_with[:include_profiles] == true
    end
  end

  describe "pagination, partition scoping, privacy redaction, and errors" do
    test "clamps limit to max 200, forwards partition, and strips forbidden privacy keys" do
      scope = scope_with_permissions(["devices.view"])

      summary_conn =
        build_conn()
        |> assign(:current_scope, scope)
        |> PassiveVisibilityController.summary(%{"filter" => %{"partition" => "edge-01"}})

      assert %{"data" => summary_data} = json_response(summary_conn, 200)
      assert summary_data["partition"] == "edge-01"
      refute Map.has_key?(summary_data, "payload")

      protocols_conn =
        build_conn()
        |> assign(:current_scope, scope)
        |> PassiveVisibilityController.protocols(%{
          "limit" => "999",
          "offset" => "-10",
          "filter" => %{"partition" => "edge-01", "category" => "management"}
        })

      assert %{"data" => %{"items" => [proto], "pagination" => page}} =
               json_response(protocols_conn, 200)

      assert page["limit"] == 200
      assert page["offset"] == 0
      assert proto["protocol"] == "gnmi.candidate"
      refute Map.has_key?(proto, "dns_query")
      assert_received {:called, :protocols, opts}
      assert opts[:category] == "management"
      assert opts[:partition] == "edge-01"

      device_conn =
        build_conn()
        |> assign(:current_scope, scope)
        |> PassiveVisibilityController.device_visibility(%{"uid" => "dev-synthetic-01"})

      assert %{"data" => device_data} = json_response(device_conn, 200)
      assert device_data["device_uid"] == "dev-synthetic-01"
      refute Map.has_key?(device_data, "uri")
      refute Map.has_key?(device_data, "cmdline")
    end

    test "returns 400 for invalid device UID and 404 when device is absent" do
      scope = scope_with_permissions(["devices.view"])

      bad_conn =
        build_conn()
        |> assign(:current_scope, scope)
        |> PassiveVisibilityController.device_visibility(%{"uid" => "../bad/uid"})

      assert %{"error" => _} = json_response(bad_conn, 400)

      missing_conn =
        build_conn()
        |> assign(:current_scope, scope)
        |> PassiveVisibilityController.device_visibility(%{"uid" => "missing-device"})

      assert %{"error" => "device not found"} = json_response(missing_conn, 404)
    end
  end

  defp scope_with_permissions(permissions) do
    %Scope{
      user: %{id: Ecto.UUID.generate(), email: "analyst@example.test", role: :viewer},
      permissions: MapSet.new(permissions)
    }
  end
end
