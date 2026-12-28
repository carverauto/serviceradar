defmodule ServiceRadarWebNGWeb.Api.SnmpWalkControllerTest do
  use ExUnit.Case, async: false

  import Phoenix.ConnTest, only: [build_conn: 0, json_response: 2]
  import Plug.Conn, only: [assign: 3]

  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNGWeb.Api.SnmpWalkController

  @moduletag :db_free

  defmodule FakeWalk do
    @moduledoc false
    def start_walk(_scope, %{"community" => _}), do: {:error, :raw_credentials_not_allowed}
    def start_walk(_scope, %{"oid" => "bad"}), do: {:error, :invalid_oid}
    def start_walk(_scope, %{"device_uid" => "no-creds"}), do: {:error, :no_snmp_credentials}

    def start_walk(%{user: %{role: :viewer}}, _params), do: {:error, :forbidden}

    def start_walk(_scope, params) do
      {:ok,
       %{
         command_id: "11111111-1111-4111-8111-111111111111",
         status: "queued",
         device_uid: params["device_uid"],
         target_ip: "192.0.2.10",
         agent_id: "agent-synth-01",
         root_oid: params["oid"] || "1.3.6.1.2.1.1",
         max_varbinds: 250,
         timeout_seconds: 10
       }}
    end

    def get_walk(_scope, "11111111-1111-4111-8111-111111111111") do
      {:ok,
       %{
         command_id: "11111111-1111-4111-8111-111111111111",
         status: "completed",
         device_uid: "dev-synth-01",
         target_ip: "192.0.2.10",
         root_oid: "1.3.6.1.2.1.1",
         duration_ms: 42,
         truncated: false,
         varbind_count: 1,
         error: nil,
         varbinds: [
           %{
             oid: "1.3.6.1.2.1.1.1.0",
             module: "SNMPv2-MIB",
             name: "sysDescr",
             instance: "0",
             type: "OCTET STRING",
             raw_value: "Synthetic Switch OS",
             display_value: "Synthetic Switch OS",
             units: nil,
             resolved: true
           }
         ]
       }}
    end

    def get_walk(_scope, _id), do: {:error, :not_found}
  end

  setup do
    old = Application.get_env(:serviceradar_web_ng, :snmp_walk_module)
    Application.put_env(:serviceradar_web_ng, :snmp_walk_module, FakeWalk)

    on_exit(fn ->
      if is_nil(old),
        do: Application.delete_env(:serviceradar_web_ng, :snmp_walk_module),
        else: Application.put_env(:serviceradar_web_ng, :snmp_walk_module, old)
    end)

    scope = %Scope{user: %{id: "00000000-0000-4000-8000-000000000010", role: :operator}}
    %{conn: assign(build_conn(), :current_scope, scope)}
  end

  test "returns 401 when unauthenticated" do
    assert %{"error" => "unauthorized"} =
             json_response(SnmpWalkController.create(build_conn(), %{}), 401)
  end

  test "starts a walk with 202 and fetches translated results with 200", %{conn: conn} do
    assert %{
             "data" => %{
               "command_id" => "11111111-1111-4111-8111-111111111111",
               "status" => "queued",
               "target_ip" => "192.0.2.10"
             }
           } =
             json_response(
               SnmpWalkController.create(conn, %{"device_uid" => "dev-synth-01", "oid" => "1.3.6.1.2.1.1"}),
               202
             )

    assert %{
             "data" => %{
               "status" => "completed",
               "varbind_count" => 1,
               "varbinds" => [%{"name" => "sysDescr", "module" => "SNMPv2-MIB"}]
             }
           } =
             json_response(
               SnmpWalkController.show(conn, %{"id" => "11111111-1111-4111-8111-111111111111"}),
               200
             )
  end

  test "maps validation, credential, and RBAC errors to proper HTTP statuses", %{conn: conn} do
    assert %{"error" => "raw_credentials_not_allowed"} =
             json_response(SnmpWalkController.create(conn, %{"community" => "secret"}), 400)

    assert %{"error" => "invalid_oid"} =
             json_response(SnmpWalkController.create(conn, %{"oid" => "bad"}), 400)

    assert %{"error" => "no_snmp_credentials"} =
             json_response(SnmpWalkController.create(conn, %{"device_uid" => "no-creds"}), 422)

    viewer_conn =
      assign(build_conn(), :current_scope, %Scope{
        user: %{id: "00000000-0000-4000-8000-000000000011", role: :viewer}
      })

    assert %{"error" => "forbidden"} =
             json_response(SnmpWalkController.create(viewer_conn, %{"device_uid" => "dev-synth-01"}), 403)
  end
end
