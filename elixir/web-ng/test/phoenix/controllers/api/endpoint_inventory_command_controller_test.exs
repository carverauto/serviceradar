defmodule ServiceRadarWebNGWeb.Api.EndpointInventoryCommandControllerTest do
  use ServiceRadarWebNGWeb.ConnCase, async: false
  use ServiceRadarWebNG.AshTestHelpers

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Identity.ApiToken
  alias ServiceRadarWebNG.Auth.Guardian

  @moduletag :web_ng_shared_fixture_db

  defmodule CommandBusStub do
    @moduledoc false
    def dispatch_endpoint_inventory_cache_query(agent_id, query, opts) do
      notify({:ask, agent_id, query, opts})
      {:ok, "cmd-query-1"}
    end

    def dispatch_endpoint_inventory_cohort_cache_query(query, opts) do
      notify({:ask_hosts, opts[:agent_ids], query, opts})

      default_result =
        {:ok,
         %{
           query_id: "cohort-1",
           command_type: "endpoint_inventory.cohort_cache_query",
           response_subject: "agent_commands:cohort-1",
           coverage: %{targeted: 2, answered: 1},
           results: [
             %{
               agent_id: "agent-1",
               success: true,
               payload: %{"matched" => true},
               gateway_node: "gateway@host01",
               response_subject: "agent_commands:cohort-1"
             }
           ],
           dispatches: [
             %{agent_id: "agent-1", command_id: "cmd-1", status: :dispatched},
             %{agent_id: "agent-2", status: :failed, reason: {:agent_offline, "agent-2"}}
           ]
         }}

      Application.get_env(:serviceradar_web_ng, :endpoint_inventory_cohort_stub_result, default_result)
    end

    def dispatch_endpoint_inventory_force_fresh_scan(agent_id, payload, opts) do
      notify({:scan, agent_id, payload, opts})

      result = Application.get_env(:serviceradar_web_ng, :endpoint_inventory_scan_stub_result, {:ok, "cmd-scan-1"})
      result
    end

    defp notify(msg) do
      if pid = Application.get_env(:serviceradar_web_ng, :endpoint_inventory_api_test_pid) do
        send(pid, msg)
      end
    end
  end

  setup do
    previous_bus = Application.get_env(:serviceradar_web_ng, :endpoint_inventory_command_bus)
    previous_cohort_result = Application.get_env(:serviceradar_web_ng, :endpoint_inventory_cohort_stub_result)
    previous_scan_result = Application.get_env(:serviceradar_web_ng, :endpoint_inventory_scan_stub_result)
    Application.put_env(:serviceradar_web_ng, :endpoint_inventory_command_bus, CommandBusStub)
    Application.put_env(:serviceradar_web_ng, :endpoint_inventory_api_test_pid, self())

    on_exit(fn ->
      restore_env(:endpoint_inventory_command_bus, previous_bus)
      restore_env(:endpoint_inventory_cohort_stub_result, previous_cohort_result)
      restore_env(:endpoint_inventory_scan_stub_result, previous_scan_result)
      Application.delete_env(:serviceradar_web_ng, :endpoint_inventory_api_test_pid)
    end)

    uid = "sr:endpoint-inv-#{System.unique_integer([:positive])}"
    agent_id = "agent-#{uid}"
    device = device_fixture(%{uid: uid, agent_id: agent_id, partition: "default"})

    %{device: device, agent_id: agent_id}
  end

  test "unauthenticated and legacy static API keys are rejected with 401", %{device: device} do
    prev_api_auth = Application.get_env(:serviceradar_web_ng, :api_auth)
    Application.put_env(:serviceradar_web_ng, :api_auth, api_keys: ["static-test-key"])

    on_exit(fn -> restore_env(:api_auth, prev_api_auth) end)

    assert json_response(
             post(build_conn(), ~p"/api/v1/devices/#{device.uid}/endpoint-inventory/query", %{"name" => "curl"}),
             401
           )

    static_resp =
      build_conn()
      |> put_req_header("x-api-key", "static-test-key")
      |> post(~p"/api/v1/devices/#{device.uid}/endpoint-inventory/scan", %{})
      |> json_response(401)

    assert static_resp["error"] == "unauthorized"
  end

  test "read-only API keys and viewers without permissions receive 403", %{device: device} do
    admin = admin_user_fixture()
    {_record, read_key} = api_key(admin, "read")

    read_resp =
      build_conn()
      |> put_req_header("x-api-key", read_key)
      |> post(~p"/api/v1/devices/#{device.uid}/endpoint-inventory/query", %{"name" => "curl"})
      |> json_response(403)

    assert read_resp["error"] == "insufficient_scope"

    viewer = viewer_user_fixture()

    assert build_conn()
           |> log_in_api_user(viewer)
           |> put_req_header("content-type", "application/json")
           |> post(~p"/api/v1/devices/#{device.uid}/endpoint-inventory/query", %{"name" => "curl"})
           |> json_response(403)

    # Operators hold endpoint_inventory.query, NOT endpoint_inventory.force_fresh_scan
    operator = operator_user_fixture()

    assert build_conn()
           |> log_in_api_user(operator)
           |> put_req_header("content-type", "application/json")
           |> post(~p"/api/v1/devices/#{device.uid}/endpoint-inventory/scan", %{})
           |> json_response(403)
  end

  test "operator can query a device and a cohort", %{device: device, agent_id: agent_id} do
    operator = operator_user_fixture()
    conn = build_conn() |> log_in_api_user(operator) |> put_req_header("content-type", "application/json")

    resp =
      conn
      |> post(~p"/api/v1/devices/#{device.uid}/endpoint-inventory/query", %{
        "name" => "curl",
        "source" => "dpkg"
      })
      |> json_response(202)

    assert resp["data"]["command_id"] == "cmd-query-1"
    assert resp["data"]["agent_id"] == agent_id
    assert_received {:ask, ^agent_id, %{mode: "detail", predicate: %{name: "curl", package_manager: "dpkg"}}, _opts}

    for {body, code} <- [
          {%{"name" => "curl", "versoin" => "8.0"}, "unknown_fields"},
          {%{"name" => "curl", "mode" => "count", "limit" => 5}, "invalid_limit"}
        ] do
      assert conn
             |> post(~p"/api/v1/devices/#{device.uid}/endpoint-inventory/query", body)
             |> json_response(400)
             |> Map.get("error") == code
    end

    refute_received {:ask, _, _, _}

    cohort =
      conn
      |> post(~p"/api/v1/endpoint-inventory/cohort-query", %{
        "name" => "curl",
        "hosts" => "selected",
        "agent_ids" => [agent_id, "agent-2"]
      })
      |> json_response(200)

    assert cohort["data"]["query_id"] == "cohort-1"
    refute Map.has_key?(cohort["data"], "response_subject")
    assert [result] = cohort["data"]["results"]
    assert result["agent_id"] == "agent-1"
    refute Map.has_key?(result, "gateway_node")
    refute Map.has_key?(result, "response_subject")

    assert [
             %{"agent_id" => "agent-1", "status" => "dispatched"},
             %{"agent_id" => "agent-2", "status" => "failed", "reason" => "agent_offline: agent-2"}
           ] = cohort["data"]["dispatches"]

    assert_received {:ask_hosts, [^agent_id, "agent-2"], %{mode: "count", predicate: %{name: "curl"}}, _opts}

    # Cohort cap exceeded maps to 422 cohort_too_large instead of 502
    Application.put_env(
      :serviceradar_web_ng,
      :endpoint_inventory_cohort_stub_result,
      {:error, {:cohort_too_large, %{targeted: 200, cap: 128}}}
    )

    too_large =
      conn
      |> post(~p"/api/v1/endpoint-inventory/cohort-query", %{"name" => "curl"})
      |> json_response(422)

    assert too_large["error"] == "cohort_too_large"
    assert_received {:ask_hosts, :all, %{mode: "count"}, _opts}

    bad_agents =
      conn
      |> post(~p"/api/v1/endpoint-inventory/cohort-query", %{
        "name" => "curl",
        "agent_ids" => %{"unexpected" => "map"}
      })
      |> json_response(400)

    assert bad_agents["error"] == "missing_agent_ids"

    for {body, code} <- [
          {%{"hosts" => %{"x" => 1}}, "invalid_hosts"},
          {%{"hosts" => "all", "agent_ids" => [agent_id]}, "invalid_hosts"},
          {%{"hosts" => "selected"}, "missing_agent_ids"},
          {%{"agent_ids" => ""}, "missing_agent_ids"},
          {%{"agent_ids" => [agent_id, ""]}, "missing_agent_ids"},
          {%{"version" => %{"x" => 1}}, "invalid_package_filter"},
          {%{"source" => 7}, "invalid_package_filter"},
          {%{"name" => true}, "invalid_package_filter"},
          {%{"agent_ids" => nil}, "missing_agent_ids"},
          {%{"hosts" => nil}, "invalid_hosts"},
          {%{"version" => nil}, "invalid_package_filter"},
          {%{"limit" => 10}, "unknown_fields"},
          {%{"agent_id" => agent_id}, "unknown_fields"},
          {%{"timeout_ms" => 20_000}, "invalid_timeout_ms"},
          {%{"timeout_ms" => nil}, "invalid_timeout_ms"},
          {%{"partition_id" => ""}, "invalid_partition_id"}
        ] do
      assert conn
             |> post(~p"/api/v1/endpoint-inventory/cohort-query", Map.merge(%{"name" => "curl"}, body))
             |> json_response(400)
             |> Map.get("error") == code
    end

    refute_received {:ask_hosts, _, _, _}
  end

  test "admin can force fresh scan and receives 429 with retry-after when rate limited", %{
    device: device,
    agent_id: agent_id
  } do
    admin = admin_user_fixture()
    base_conn = log_in_api_user(build_conn(), admin)
    conn = put_req_header(base_conn, "content-type", "application/json")

    for ct <- ["application/x-www-form-urlencoded", "multipart/form-data; boundary=xyz"] do
      resp =
        base_conn
        |> put_req_header("content-type", ct)
        |> post(~p"/api/v1/devices/#{device.uid}/endpoint-inventory/scan", %{"sources" => ["dpkg"]})

      assert resp.status in 400..499
    end

    refute_received {:scan, _, _, _}

    resp =
      conn
      |> post(~p"/api/v1/devices/#{device.uid}/endpoint-inventory/scan", %{"sources" => ["dpkg"]})
      |> json_response(202)

    assert resp["data"]["command_id"] == "cmd-scan-1"
    assert_received {:scan, ^agent_id, %{sources: ["dpkg"]}, _opts}

    assert conn
           |> post(~p"/api/v1/devices/#{device.uid}/endpoint-inventory/scan", %{})
           |> json_response(202)

    assert_received {:scan, ^agent_id, %{sources: []}, _opts}

    json_conn = put_req_header(conn, "content-type", "application/json")

    assert json_conn
           |> post(~p"/api/v1/devices/#{device.uid}/endpoint-inventory/scan", "{}")
           |> json_response(202)

    assert_received {:scan, ^agent_id, %{sources: []}, _opts}

    assert json_conn
           |> post(~p"/api/v1/devices/#{device.uid}/endpoint-inventory/scan", "")
           |> json_response(400)
           |> Map.get("error") == "invalid_request"

    refute_received {:scan, _, _, _}

    for path <- [
          ~p"/api/v1/devices/#{device.uid}/endpoint-inventory/scan",
          ~p"/api/v1/devices/#{device.uid}/endpoint-inventory/query",
          ~p"/api/v1/endpoint-inventory/cohort-query"
        ],
        body <- [~s(["dpkg"]), ~s("curl"), "7"] do
      assert json_conn
             |> post(path, body)
             |> json_response(400)
             |> Map.get("error") == "invalid_request"
    end

    # Query params do not supply body inputs
    assert conn
           |> post("/api/v1/devices/#{device.uid}/endpoint-inventory/query?name=curl", %{})
           |> json_response(400)
           |> Map.get("error") == "missing_package_name"

    refute_received {:scan, _, _, _}
    refute_received {:ask, _, _, _}
    refute_received {:ask_hosts, _, _, _}

    Application.put_env(
      :serviceradar_web_ng,
      :endpoint_inventory_scan_stub_result,
      {:error, {:rate_limited, :endpoint_inventory_force_fresh_scan, 42}}
    )

    assert conn
           |> post(~p"/api/v1/devices/#{device.uid}/endpoint-inventory/scan", %{"source" => "dpkg"})
           |> json_response(400)
           |> Map.get("error") == "unknown_fields"

    for sources <- [[], [""], "dpkg", nil] do
      assert conn
             |> post(~p"/api/v1/devices/#{device.uid}/endpoint-inventory/scan", %{"sources" => sources})
             |> json_response(400)
             |> Map.get("error") == "invalid_sources"
    end

    limited = post(conn, ~p"/api/v1/devices/#{device.uid}/endpoint-inventory/scan", %{})
    assert limited.status == 429
    assert get_resp_header(limited, "retry-after") == ["42"]
    assert json_response(limited, 429)["error"] == "rate_limited"
  end

  test "rejects narrow-scoped OAuth token outside allowlist", %{device: device} do
    admin = admin_user_fixture()
    {:ok, token, _claims} = Guardian.create_api_token(admin, scopes: ["plugin.publish"])

    denied =
      build_conn()
      |> put_req_header("authorization", "Bearer #{token}")
      |> post(~p"/api/v1/devices/#{device.uid}/endpoint-inventory/query", %{"name" => "curl"})
      |> json_response(403)

    assert denied["error"] == "insufficient_scope"
  end

  defp api_key(user, scope) do
    token =
      "sr_ep_#{System.unique_integer([:positive])}_" <> Base.url_encode64(:crypto.strong_rand_bytes(16), padding: false)

    record =
      ApiToken
      |> Ash.Changeset.for_create(:create, %{name: "Test Key", user_id: user.id, scope: scope, token: token},
        actor: SystemActor.system(:endpoint_inventory_api_test)
      )
      |> Ash.create!(actor: SystemActor.system(:endpoint_inventory_api_test))

    {record, token}
  end

  defp restore_env(key, nil), do: Application.delete_env(:serviceradar_web_ng, key)
  defp restore_env(key, val), do: Application.put_env(:serviceradar_web_ng, key, val)
end
