defmodule ServiceRadarWebNGWeb.Api.NetperfControllerTest do
  use ServiceRadarWebNGWeb.ConnCase, async: false
  use ServiceRadarWebNG.AshTestHelpers

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Identity.ApiToken
  alias ServiceRadar.Infrastructure.Agent
  alias ServiceRadar.Monitoring.NetperfPolicy
  alias ServiceRadar.Monitoring.NetperfProfile
  alias ServiceRadar.Monitoring.NetperfResponder

  @moduletag :web_ng_shared_fixture_db

  defmodule CommandBusStub do
    @moduledoc false
    def dispatch_netperf_run(sender_agent_id, params, opts) do
      if pid = Application.get_env(:serviceradar_web_ng, :netperf_api_test_pid) do
        send(pid, {:netperf_run_dispatched, sender_agent_id, params, opts})
      end

      Application.get_env(:serviceradar_web_ng, :netperf_api_dispatch_result, {:ok, "cmd-netperf-1"})
    end
  end

  setup do
    prev_bus = Application.get_env(:serviceradar_web_ng, :netperf_command_bus)
    Application.put_env(:serviceradar_web_ng, :netperf_command_bus, CommandBusStub)
    Application.put_env(:serviceradar_web_ng, :netperf_api_test_pid, self())

    on_exit(fn ->
      restore_env(:netperf_command_bus, prev_bus)
      Application.delete_env(:serviceradar_web_ng, :netperf_api_test_pid)
      Application.delete_env(:serviceradar_web_ng, :netperf_api_dispatch_result)
    end)

    :ok
  end

  test "unauthenticated, static API key, read-only key, and viewer are rejected" do
    prev_api_auth = Application.get_env(:serviceradar_web_ng, :api_auth)
    Application.put_env(:serviceradar_web_ng, :api_auth, api_keys: ["static-netperf-key"])
    on_exit(fn -> restore_env(:api_auth, prev_api_auth) end)

    assert json_response(get(build_conn(), ~p"/api/admin/netperf/policies"), 401)

    assert build_conn()
           |> put_req_header("x-api-key", "static-netperf-key")
           |> get(~p"/api/admin/netperf/policies")
           |> json_response(401)

    operator = operator_user_fixture()
    {_rec, read_key} = api_key(operator, "read")

    assert build_conn()
           |> put_req_header("x-api-key", read_key)
           |> get(~p"/api/admin/netperf/policies")
           |> json_response(200)

    assert build_conn()
           |> put_req_header("x-api-key", read_key)
           |> post(~p"/api/admin/netperf/profiles", %{"name" => "Denied"})
           |> json_response(403)
           |> Map.get("error") == "insufficient_scope"

    viewer = viewer_user_fixture()

    assert build_conn()
           |> log_in_api_user(viewer)
           |> get(~p"/api/admin/netperf/policies")
           |> json_response(403)
  end

  test "full Netperf lifecycle: profiles, responders, authority_epoch, policies, and on-demand run" do
    operator = operator_user_fixture()
    base_conn = log_in_api_user(build_conn(), operator)
    conn = put_req_header(base_conn, "content-type", "application/json")

    hub_uid = "netperf-hub-#{System.unique_integer([:positive])}"
    spoke_uid = "netperf-spoke-#{System.unique_integer([:positive])}"
    register_agent!(hub_uid, "198.51.100.41")
    register_agent!(spoke_uid, "198.51.100.42")

    # 1. Profile create / update / validation
    profile_name = "API Profile #{System.unique_integer([:positive])}"

    profile_resp =
      conn
      |> post(~p"/api/admin/netperf/profiles", %{
        "name" => profile_name,
        "protocol" => "udp",
        "direction" => "bidirectional",
        "bandwidth_bps" => 25_000_000,
        "duration_sec" => 10,
        "omit_sec" => 2,
        "parallel" => 2,
        "packet_length" => 1200,
        "interval_seconds" => 300
      })
      |> json_response(201)

    profile_id = profile_resp["data"]["id"]
    assert profile_resp["data"]["protocol"] == "udp"

    updated_profile =
      conn
      |> patch(~p"/api/admin/netperf/profiles/#{profile_id}", %{"duration_sec" => 12})
      |> json_response(200)

    assert updated_profile["data"]["duration_sec"] == 12

    # 2. Responder create / update / bump_authority_epoch / disable / enable
    resp_create =
      conn
      |> post(~p"/api/admin/netperf/responders", %{
        "agent_uid" => hub_uid,
        "name" => "API Hub Responder",
        "advertise_address" => "198.51.100.41",
        "listen_port" => 5199,
        "udp_enabled" => true,
        "enabled" => true
      })
      |> json_response(201)

    responder_id = resp_create["data"]["id"]
    assert resp_create["data"]["authority_epoch"] == 1

    bumped =
      conn
      |> post(~p"/api/admin/netperf/responders/#{responder_id}/bump-authority-epoch", %{})
      |> json_response(200)

    assert bumped["data"]["authority_epoch"] == 2

    disabled_resp =
      conn
      |> post(~p"/api/admin/netperf/responders/#{responder_id}/disable", %{})
      |> json_response(200)

    assert disabled_resp["data"]["enabled"] == false
    assert disabled_resp["data"]["authority_epoch"] == 3

    enabled_resp =
      conn
      |> post(~p"/api/admin/netperf/responders/#{responder_id}/enable", %{})
      |> json_response(200)

    assert enabled_resp["data"]["enabled"] == true
    assert enabled_resp["data"]["authority_epoch"] == 3

    patched_off =
      conn
      |> patch(~p"/api/admin/netperf/responders/#{responder_id}", %{"enabled" => false, "max_concurrent_sessions" => 3})
      |> json_response(200)

    assert patched_off["data"]["enabled"] == false
    assert patched_off["data"]["authority_epoch"] == 4

    patched_on =
      conn
      |> patch(~p"/api/admin/netperf/responders/#{responder_id}", %{"enabled" => true})
      |> json_response(200)

    assert patched_on["data"]["enabled"] == true
    assert patched_on["data"]["authority_epoch"] == 4

    rejected_agent_change =
      conn
      |> patch(~p"/api/admin/netperf/responders/#{responder_id}", %{"agent_uid" => "other-agent", "name" => "x"})
      |> json_response(400)

    assert rejected_agent_change["error"] == "invalid_request"

    # 3. Policy create / update / disable / enable + responder link sync
    policy_name = "API Policy #{System.unique_integer([:positive])}"

    misspelled_selector =
      conn
      |> post(~p"/api/admin/netperf/policies", %{
        "name" => policy_name,
        "enabled" => true,
        "profile_id" => profile_id,
        "responder_ids" => [responder_id],
        "spoke_selecter" => %{"partition_id" => "default"}
      })
      |> json_response(400)

    assert misspelled_selector["error"] == "invalid_request"
    assert misspelled_selector["message"] =~ "spoke_selecter"

    unrestricting_selectors = [
      %{"agent_uids" => []},
      %{"agent_uids" => nil},
      %{"partition_id" => nil},
      %{"partition_id" => " "},
      %{"tags" => %{}},
      %{"tags" => nil},
      %{"srql_query" => nil},
      %{"partition_id" => "default", "agent_uid" => ["agent-01"]}
    ]

    for selector <- unrestricting_selectors do
      assert conn
             |> post(~p"/api/admin/netperf/policies", %{
               "name" => policy_name,
               "mode" => "hub_and_spoke",
               "enabled" => true,
               "profile_id" => profile_id,
               "responder_ids" => [responder_id],
               "spoke_selector" => selector
             })
             |> json_response(400)
             |> Map.get("error") == "invalid_request"
    end

    policy_create =
      conn
      |> post(~p"/api/admin/netperf/policies", %{
        "name" => policy_name,
        "mode" => "hub_and_spoke",
        "enabled" => true,
        "profile_id" => profile_id,
        "responder_ids" => [responder_id],
        "spoke_selector" => %{"partition_id" => "default"}
      })
      |> json_response(201)

    policy_id = policy_create["data"]["id"]
    assert policy_create["data"]["responder_ids"] == [responder_id]

    for body <-
          [
            %{"responder_ids" => [""]},
            %{"responder_ids" => [String.replace(responder_id, "-", "")]},
            %{"profile_id" => String.replace(profile_id, "-", "")},
            %{"spoke_selector" => nil},
            %{"spoke_partition_id" => nil, "spoke_selector" => "default"},
            %{},
            %{"enable" => false}
          ] ++ Enum.map(unrestricting_selectors, &%{"spoke_selector" => &1}) do
      assert conn
             |> patch(~p"/api/admin/netperf/policies/#{policy_id}", body)
             |> json_response(400)
             |> Map.get("error") == "invalid_request"
    end

    # Responder and profile reject empty / misspelled PATCH without bumping authority_epoch
    before_epoch =
      conn
      |> get(~p"/api/admin/netperf/responders/#{responder_id}")
      |> json_response(200)
      |> get_in(["data", "authority_epoch"])

    for body <- [%{}, %{"enable" => false}] do
      assert conn
             |> patch(~p"/api/admin/netperf/responders/#{responder_id}", body)
             |> json_response(400)
             |> Map.get("error") == "invalid_request"

      assert conn
             |> patch(~p"/api/admin/netperf/profiles/#{profile_id}", body)
             |> json_response(400)
             |> Map.get("error") == "invalid_request"
    end

    after_epoch =
      conn
      |> get(~p"/api/admin/netperf/responders/#{responder_id}")
      |> json_response(200)
      |> get_in(["data", "authority_epoch"])

    assert after_epoch == before_epoch

    # responder_ids-only policy update remains valid and canonicalizes uppercase UUIDs
    sync_only =
      conn
      |> patch(~p"/api/admin/netperf/policies/#{policy_id}", %{
        "responder_ids" => [String.upcase(responder_id), responder_id]
      })
      |> json_response(200)

    assert sync_only["data"]["responder_ids"] == [responder_id]
    assert sync_only["data"]["authority_epoch"] == 2

    unchanged = conn |> get(~p"/api/admin/netperf/policies/#{policy_id}") |> json_response(200)
    assert unchanged["data"]["responder_ids"] == [responder_id]
    assert unchanged["data"]["spoke_selector"] == %{"partition_id" => "default"}

    policy_disable =
      conn
      |> post(~p"/api/admin/netperf/policies/#{policy_id}/disable", %{})
      |> json_response(200)

    assert policy_disable["data"]["enabled"] == false
    assert policy_disable["data"]["authority_epoch"] == 3

    policy_enable =
      conn
      |> post(~p"/api/admin/netperf/policies/#{policy_id}/enable", %{})
      |> json_response(200)

    assert policy_enable["data"]["enabled"] == true

    # Profile in use cannot be deleted (409 conflict)
    in_use =
      conn
      |> delete(~p"/api/admin/netperf/profiles/#{profile_id}")
      |> json_response(409)

    assert in_use["error"] == "profile_in_use"

    # 4. On-demand run_netperf_test
    run_resp =
      conn
      |> post(~p"/api/admin/netperf/runs", %{
        "sender_agent_id" => spoke_uid,
        "responder_agent_id" => hub_uid,
        "target_address" => "198.51.100.41",
        "target_port" => 5199,
        "protocol" => "udp",
        "direction" => "download",
        "bandwidth_bps" => 50_000_000,
        "duration_sec" => 5,
        "omit_sec" => 1,
        "parallel" => 2,
        "packet_length" => 1200
      })
      |> json_response(202)

    assert run_resp["data"]["command_id"] == "cmd-netperf-1"
    assert_received {:netperf_run_dispatched, ^spoke_uid, dispatch_params, opts}
    assert opts[:actor].id == operator.id
    assert dispatch_params.responder_agent_id == hub_uid
    assert dispatch_params.protocol == "udp"

    run_body = %{
      "sender_agent_id" => spoke_uid,
      "responder_agent_id" => hub_uid,
      "target_address" => "198.51.100.41"
    }

    for {result, status, code} <- [
          {{:error, {:agent_partition_ambiguous, spoke_uid}}, 409, "agent_partition_ambiguous"},
          {{:error, {:control_session_exit, {:timeout, :call}}}, 502, "dispatch_failed"}
        ] do
      Application.put_env(:serviceradar_web_ng, :netperf_api_dispatch_result, result)

      assert conn
             |> post(~p"/api/admin/netperf/runs", run_body)
             |> json_response(status)
             |> Map.get("error") == code

      assert_received {:netperf_run_dispatched, ^spoke_uid, _, _}
    end

    Application.delete_env(:serviceradar_web_ng, :netperf_api_dispatch_result)

    # Non-scalar JSON parameters in run payload return 400 invalid_request, never 500
    assert conn
           |> post(~p"/api/admin/netperf/runs", %{
             "sender_agent_id" => spoke_uid,
             "responder_agent_id" => hub_uid,
             "target_address" => "198.51.100.41",
             "target_port" => [5199]
           })
           |> json_response(400)
           |> Map.get("error") == "invalid_request"

    assert conn
           |> post(~p"/api/admin/netperf/runs", %{
             "sender_agent_id" => spoke_uid,
             "responder_agent_id" => hub_uid,
             "target_address" => "198.51.100.41",
             "duration_sec" => %{"nested" => 5}
           })
           |> json_response(400)
           |> Map.get("error") == "invalid_request"

    non_string_target =
      conn
      |> post(~p"/api/admin/netperf/runs", Map.put(run_body, "target_address", true))
      |> json_response(400)

    assert non_string_target["error"] == "invalid_request"
    assert non_string_target["message"] == "target_address must be a non-blank string"

    for body <- [
          Map.put(run_body, "bandwidth_bps", nil),
          Map.put(run_body, "protocol", nil),
          Map.put(run_body, "protocol", "UDP"),
          Map.put(run_body, "direction", "DOWNLOAD"),
          Map.put(run_body, "target_port", "5199"),
          Map.put(run_body, "responder_agent_id", nil),
          Map.delete(run_body, "target_address")
        ] do
      assert conn
             |> post(~p"/api/admin/netperf/runs", body)
             |> json_response(400)
             |> Map.get("error") == "invalid_request"
    end

    # Query params do not supply body fields
    assert conn
           |> post("/api/admin/netperf/profiles?name=QueryHijack", %{})
           |> json_response(400)
           |> Map.get("error") == "invalid_request"

    for body <- [%{"enabled" => "false"}, %{"listen_port" => "5199"}] do
      assert conn
             |> patch(~p"/api/admin/netperf/responders/#{responder_id}", body)
             |> json_response(400)
             |> Map.get("error") == "invalid_request"
    end

    # Non-JSON form / multipart bodies are rejected with 4xx before dispatch
    for ct <- ["application/x-www-form-urlencoded", "multipart/form-data; boundary=xyz"] do
      resp =
        base_conn
        |> put_req_header("content-type", ct)
        |> post(~p"/api/admin/netperf/runs", run_body)

      assert resp.status in 400..499
    end

    refute_received {:netperf_run_dispatched, _, _, _}

    json_conn = conn

    for {method, path} <- [
          {:post, ~p"/api/admin/netperf/runs"},
          {:post, ~p"/api/admin/netperf/profiles"},
          {:post, ~p"/api/admin/netperf/responders"},
          {:post, ~p"/api/admin/netperf/policies"},
          {:patch, ~p"/api/admin/netperf/profiles/#{profile_id}"},
          {:patch, ~p"/api/admin/netperf/responders/#{responder_id}"},
          {:patch, ~p"/api/admin/netperf/policies/#{policy_id}"}
        ],
        body <- [Jason.encode!([run_body]), ~s("x")] do
      assert json_conn
             |> dispatch(@endpoint, method, path, body)
             |> json_response(400)
             |> Map.get("error") == "invalid_request"
    end

    refute_received {:netperf_run_dispatched, _, _, _}

    for {duration_sec, omit_sec} <- [{1, 0}, {5, 1}] do
      assert conn
             |> post(~p"/api/admin/netperf/runs", Map.put(run_body, "duration_sec", duration_sec))
             |> json_response(202)

      assert_received {:netperf_run_dispatched, ^spoke_uid, %{duration_sec: ^duration_sec, omit_sec: ^omit_sec}, _}
    end

    assert conn
           |> post(~p"/api/admin/netperf/runs", run_body |> Map.put("duration_sec", 1) |> Map.put("omit_sec", 1))
           |> json_response(400)
           |> Map.get("error") == "invalid_request"

    refute_received {:netperf_run_dispatched, _, _, _}

    # 5. Deletes in dependency order
    assert conn |> delete(~p"/api/admin/netperf/policies/#{policy_id}") |> response(204)
    assert {:error, _} = NetperfPolicy.get_by_id(policy_id, actor: system_actor())

    assert conn |> delete(~p"/api/admin/netperf/responders/#{responder_id}") |> response(204)
    assert {:error, _} = NetperfResponder.get_by_id(responder_id, actor: system_actor())

    assert conn |> delete(~p"/api/admin/netperf/profiles/#{profile_id}") |> response(204)
    assert {:error, _} = NetperfProfile.get_by_id(profile_id, actor: system_actor())
  end

  defp register_agent!(uid, ip) do
    Agent
    |> Ash.Changeset.for_create(:register, %{uid: uid, ip: ip, host: "#{uid}.example.com"}, actor: system_actor())
    |> Ash.create!()
  end

  defp api_key(user, scope) do
    token =
      "sr_np_#{System.unique_integer([:positive])}_" <> Base.url_encode64(:crypto.strong_rand_bytes(16), padding: false)

    record =
      ApiToken
      |> Ash.Changeset.for_create(:create, %{name: "NP Key", user_id: user.id, scope: scope, token: token},
        actor: SystemActor.system(:netperf_api_test)
      )
      |> Ash.create!(actor: SystemActor.system(:netperf_api_test))

    {record, token}
  end

  defp restore_env(key, nil), do: Application.delete_env(:serviceradar_web_ng, key)
  defp restore_env(key, val), do: Application.put_env(:serviceradar_web_ng, key, val)
end
