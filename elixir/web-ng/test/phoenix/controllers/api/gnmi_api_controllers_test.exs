defmodule ServiceRadarWebNGWeb.Api.GnmiApiControllersTest do
  use ExUnit.Case, async: false

  import Phoenix.ConnTest, only: [build_conn: 0, json_response: 2]
  import Plug.Conn, only: [assign: 3, get_resp_header: 2]

  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNGWeb.Api.GnmiAssignmentController
  alias ServiceRadarWebNGWeb.Api.GnmiCapabilitiesController
  alias ServiceRadarWebNGWeb.Api.GnmiEdgeCredentialController
  alias ServiceRadarWebNGWeb.Api.GnmiProfileController

  @moduletag :db_free

  defmodule FakeGnmiService do
    @moduledoc false

    def list_profiles(%{user: %{role: :viewer}}, _opts), do: {:error, :forbidden}

    def list_profiles(scope, opts \\ []) do
      send_trace({:list_profiles, scope, opts})
      {:ok, [sample_profile()]}
    end

    def get_profile(_scope, "missing"), do: {:error, :not_found}
    def get_profile(_scope, id), do: {:ok, %{sample_profile() | id: id}}

    def create_profile(_scope, attrs) do
      send_trace({:create_profile, attrs})

      {:ok,
       Map.merge(sample_profile(), %{
         name: attrs[:name],
         preset: attrs[:preset] || :standard_interface,
         port: attrs[:port] || 6030
       })}
    end

    def update_profile(_scope, "missing", _attrs, _opts), do: {:error, :not_found}

    def update_profile(_scope, id, attrs, _opts \\ []) do
      {:ok, Map.merge(sample_profile(), %{id: id, name: attrs[:name] || "Updated"})}
    end

    def delete_profile(_scope, "missing", _opts), do: {:error, :not_found}
    def delete_profile(_scope, _id, _opts \\ []), do: :ok

    def sync_profiles(scope) do
      send_trace({:sync_profiles, scope})
      {:ok, %{compiled_targets: 4, version: 7}}
    end

    def preview_targets(_scope, target_query) do
      {:ok, [%{uid: "sr:synth-leaf-01", hostname: "leaf-01.example.com", ip: "192.0.2.11", query: target_query}]}
    end

    def list_assignments(_scope, _filters \\ %{}), do: {:ok, [sample_assignment()]}
    def get_assignment(_scope, "missing"), do: {:error, :not_found}
    def get_assignment(_scope, id), do: {:ok, %{sample_assignment() | id: id}}

    def devices_by_uid(_scope, uids) do
      Map.new(uids, fn uid -> {uid, %{uid: uid, hostname: "leaf-01.example.com", ip: "192.0.2.11"}} end)
    end

    def probe_capabilities(%{user: %{role: :viewer}}, _params), do: {:error, :forbidden}
    def probe_capabilities(nil, _params), do: {:error, :unauthorized}
    def probe_capabilities(_scope, %{"endpoint" => ""}), do: {:error, :missing_endpoint}

    def probe_capabilities(scope, params) do
      send_trace({:probe_capabilities, scope, params})

      {:ok,
       %{
         "target" => params["endpoint"] || params["target"] || "192.0.2.11:6030",
         "gnmi_version" => "0.10.0",
         "supported_encodings" => ["PROTO", "JSON_IETF"],
         "supported_models" => [%{"name" => "openconfig-interfaces", "version" => "2.4.1"}]
       }}
    end

    defp sample_profile do
      %{
        id: "11111111-1111-4111-8111-111111111111",
        name: "AI Fabric RoCE",
        description: "Synthetic AI Fabric profile",
        enabled: true,
        priority: 10,
        preset: :spectrum_x_roce,
        target_query: "in:devices vendor:NVIDIA",
        pool_id: "pool-edge-01",
        partition_id: "default",
        port: 9339,
        connection_mode: :dial_in,
        tls_mode: :mtls,
        require_alpn_h2: true,
        ca_pem_ref: nil,
        server_name_override: nil,
        sample_interval_seconds: 10,
        heartbeat_interval_seconds: 60,
        max_in_flight: 16,
        subscriptions: [%{"path" => "/interfaces/interface/state/counters", "mode" => "SAMPLE"}],
        metric_mappings: [],
        credential_secret_id: "22222222-2222-4222-8222-222222222222",
        credential_rule_id: nil,
        revision: 3,
        inserted_at: ~U[2026-01-01 00:00:00Z],
        updated_at: ~U[2026-01-01 00:00:00Z]
      }
    end

    defp sample_assignment do
      %{
        id: "33333333-3333-4333-8333-333333333333",
        profile_id: "11111111-1111-4111-8111-111111111111",
        override_id: "55555555-5555-4555-8555-555555555555",
        device_uid: "sr:synth-leaf-01",
        pool_id: "pool-edge-01",
        partition_id: "default",
        endpoint: "192.0.2.11:9339",
        server_name: nil,
        tunnel_target_id: nil,
        connection_mode: :dial_in,
        block_id: 1,
        revision: 3,
        enabled: true,
        credential_secret_id: "22222222-2222-4222-8222-222222222222",
        credential_grant_id: "grant-01",
        grant_expires_at: ~U[2026-01-01 01:00:00Z],
        sync_status: :synced,
        last_update_at: ~U[2026-01-01 00:05:00Z],
        last_puback_at: ~U[2026-01-01 00:05:01Z],
        gap_count: 0,
        redacted_error: nil,
        capabilities_cache: %{},
        inserted_at: ~U[2026-01-01 00:00:00Z],
        updated_at: ~U[2026-01-01 00:00:00Z]
      }
    end

    defp send_trace(msg) do
      pid = Process.get(:gnmi_ctrl_test_pid) || Process.whereis(:gnmi_ctrl_test_runner)
      if is_pid(pid), do: send(pid, msg)
    end
  end

  defmodule FakeRedeemer do
    @moduledoc false

    def redeem(%{"grant_id" => "bad-endpoint"}), do: {:error, :invalid_endpoint}

    def redeem(params) do
      {:ok,
       %{
         "ok" => true,
         "component_id" => params["component_id"],
         "grant_id" => params["grant_id"],
         "username" => "synthetic-gnmi-user",
         "password" => "synthetic-ephemeral-token"
       }}
    end
  end

  setup do
    Process.put(:gnmi_ctrl_test_pid, self())
    if Process.whereis(:gnmi_ctrl_test_runner), do: Process.unregister(:gnmi_ctrl_test_runner)
    Process.register(self(), :gnmi_ctrl_test_runner)

    old_service = Application.get_env(:serviceradar_web_ng, :gnmi_service)
    old_redeemer = Application.get_env(:serviceradar_web_ng, :gnmi_credential_redeemer)
    old_verifier = Application.get_env(:serviceradar_web_ng, :gnmi_edge_peer_verifier)

    Application.put_env(:serviceradar_web_ng, :gnmi_service, FakeGnmiService)
    Application.put_env(:serviceradar_web_ng, :gnmi_credential_redeemer, FakeRedeemer)

    on_exit(fn ->
      if Process.whereis(:gnmi_ctrl_test_runner) == self(), do: Process.unregister(:gnmi_ctrl_test_runner)
      restore_env(:gnmi_service, old_service)
      restore_env(:gnmi_credential_redeemer, old_redeemer)
      restore_env(:gnmi_edge_peer_verifier, old_verifier)
    end)

    operator = %Scope{user: %{id: "00000000-0000-4000-8000-000000000010", role: :operator}}
    viewer = %Scope{user: %{id: "00000000-0000-4000-8000-000000000020", role: :viewer}}

    %{
      operator_conn: assign(build_conn(), :current_scope, operator),
      viewer_conn: assign(build_conn(), :current_scope, viewer)
    }
  end

  defp restore_env(key, nil), do: Application.delete_env(:serviceradar_web_ng, key)
  defp restore_env(key, val), do: Application.put_env(:serviceradar_web_ng, key, val)

  describe "GnmiCapabilitiesController.probe/2" do
    test "rejects raw credential fields with 400 raw_credentials_not_allowed", %{
      operator_conn: conn
    } do
      for field <- ~w(username password secret private_key client_key) do
        resp =
          conn
          |> GnmiCapabilitiesController.probe(%{
            "endpoint" => "192.0.2.11:6030",
            field => "should-never-be-accepted"
          })
          |> json_response(400)

        assert resp["error"] == "raw_credentials_not_allowed"
      end
    end

    test "enforces RBAC via fallback controller and delegates valid probes", %{
      operator_conn: operator_conn,
      viewer_conn: viewer_conn
    } do
      forbidden_conn =
        %{viewer_conn | params: %{"endpoint" => "192.0.2.11:6030"}}
        |> Phoenix.Controller.put_format(:json)
        |> GnmiCapabilitiesController.call(GnmiCapabilitiesController.init(:probe))

      assert %{"errors" => %{"detail" => _}} = json_response(forbidden_conn, 403)

      assert %{"data" => %{"supported_encodings" => ["PROTO", "JSON_IETF"]}} =
               operator_conn
               |> GnmiCapabilitiesController.probe(%{"endpoint" => "192.0.2.11:6030"})
               |> json_response(200)
    end
  end

  describe "GnmiProfileController" do
    test "validates enum and port inputs before calling service", %{operator_conn: conn} do
      assert %{"error" => "invalid_request", "message" => message} =
               conn
               |> GnmiProfileController.create(%{
                 "name" => "Bad",
                 "preset" => "not_a_preset",
                 "target_query" => "in:devices"
               })
               |> json_response(400)

      assert message =~ "preset"

      assert %{"error" => "invalid_request", "message" => port_msg} =
               conn
               |> GnmiProfileController.create(%{
                 "name" => "Bad Port",
                 "port" => 70_000,
                 "target_query" => "in:devices"
               })
               |> json_response(400)

      assert port_msg =~ "port"
    end

    test "creates, sets ETag, syncs, previews, and deletes profiles", %{operator_conn: conn} do
      created_conn =
        GnmiProfileController.create(conn, %{
          "name" => "Leaf Fabric",
          "preset" => "arista_sonic_optics",
          "port" => 6030,
          "target_query" => "in:devices vendor:Arista"
        })

      assert [_etag] = get_resp_header(created_conn, "etag")
      assert %{"data" => %{"name" => "Leaf Fabric", "port" => 6030}} = json_response(created_conn, 201)
      assert_received {:create_profile, _}

      assert %{"data" => %{"compiled_targets" => 4, "version" => 7}} =
               conn |> GnmiProfileController.sync(%{}) |> json_response(200)

      assert %{"data" => [%{"uid" => "sr:synth-leaf-01"}]} =
               conn
               |> GnmiProfileController.preview(%{"target_query" => "in:devices"})
               |> json_response(200)

      deleted_conn = GnmiProfileController.delete(conn, %{"id" => "11111111-1111-4111-8111-111111111111"})
      assert deleted_conn.status == 204
    end
  end

  describe "GnmiAssignmentController" do
    test "lists and retrieves assignments with hostname and override_id and returns 404 when missing", %{
      operator_conn: conn
    } do
      assert %{
               "data" => [
                 %{
                   "device_uid" => "sr:synth-leaf-01",
                   "device_hostname" => "leaf-01.example.com",
                   "override_id" => "55555555-5555-4555-8555-555555555555"
                 }
               ]
             } =
               conn |> GnmiAssignmentController.index(%{}) |> json_response(200)

      not_found_conn =
        %{conn | params: %{"id" => "missing"}}
        |> Phoenix.Controller.put_format(:json)
        |> GnmiAssignmentController.call(GnmiAssignmentController.init(:show))

      assert %{"errors" => %{"detail" => _}} = json_response(not_found_conn, 404)
    end
  end

  describe "DeviceLive.Show gNMI capability probe event" do
    test "extracts endpoint, pool_id, server_name, and credential_grant_id from assignment" do
      scope = %Scope{
        user: %{id: "00000000-0000-4000-8000-000000000010", role: :operator},
        permissions: MapSet.new(["settings.networks.manage"])
      }

      assignment = %ServiceRadar.Gnmi.GnmiTargetAssignment{
        id: "33333333-3333-4333-8333-333333333333",
        profile_id: "11111111-1111-4111-8111-111111111111",
        device_uid: "sr:synth-leaf-01",
        pool_id: "pool-edge-01",
        endpoint: "192.0.2.11:9339",
        server_name: "leaf-01.example.com",
        credential_grant_id: "44444444-4444-4444-8444-444444444444"
      }

      socket =
        Phoenix.Component.assign(
          %Phoenix.LiveView.Socket{transport_pid: self(), assigns: %{__changed__: %{}}},
          current_scope: scope,
          device_uid: "sr:synth-leaf-01",
          device_row: %{"ip" => "192.0.2.11"},
          gnmi_context: %{
            assignment: assignment,
            candidate: %{"detected" => true, "port" => 9339}
          },
          gnmi_probe_loading: false,
          gnmi_probe_error: nil,
          gnmi_probe_result: nil,
          gnmi_probe_request_ref: nil
        )

      {:noreply, pending} =
        ServiceRadarWebNGWeb.DeviceLive.Show.handle_event("test_gnmi_capabilities", %{}, socket)

      assert pending.assigns.gnmi_probe_loading
      assert is_reference(pending.assigns.gnmi_probe_request_ref)

      assert_receive {:probe_capabilities, ^scope,
                      %{
                        "device_uid" => "sr:synth-leaf-01",
                        "endpoint" => "192.0.2.11:9339",
                        "pool_id" => "pool-edge-01",
                        "server_name" => "leaf-01.example.com",
                        "credential_grant_id" => "44444444-4444-4444-8444-444444444444"
                      }}
    end
  end

  describe "GnmiEdgeCredentialController.redeem/2" do
    test "rejects requests without mTLS peer certificate and sets no-store headers" do
      conn =
        GnmiEdgeCredentialController.redeem(build_conn(), %{
          "component_id" => "gnmi-collector-01",
          "grant_id" => "grant-01"
        })

      assert get_resp_header(conn, "cache-control") == ["no-store"]
      assert %{"ok" => false, "error" => "missing_mtls_certificate"} = json_response(conn, 401)
    end

    test "rejects unauthorized mTLS peer certificates and allows authorized components" do
      Application.put_env(:serviceradar_web_ng, :gnmi_edge_peer_verifier, fn _conn, _id ->
        {:error, :unauthorized_component}
      end)

      assert %{"ok" => false, "error" => "unauthorized_component"} =
               build_conn()
               |> GnmiEdgeCredentialController.redeem(%{
                 "component_id" => "rogue-collector",
                 "grant_id" => "grant-01"
               })
               |> json_response(401)

      Application.put_env(:serviceradar_web_ng, :gnmi_edge_peer_verifier, fn _conn, "gnmi-collector-01" ->
        :ok
      end)

      assert %{"ok" => true, "username" => "synthetic-gnmi-user"} =
               build_conn()
               |> GnmiEdgeCredentialController.redeem(%{
                 "component_id" => "gnmi-collector-01",
                 "grant_id" => "grant-01"
               })
               |> json_response(200)
    end
  end
end
