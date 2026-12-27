defmodule ServiceRadarWebNGWeb.Api.MtrControllerTest do
  use ServiceRadarWebNGWeb.ConnCase, async: false
  use ServiceRadarWebNG.AshTestHelpers

  import ServiceRadarWebNGWeb.MobileOAuthHelpers

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Identity.ApiToken
  alias ServiceRadar.Identity.User

  @moduletag :web_ng_shared_fixture_db

  defmodule MtrBusStub do
    @moduledoc false
    def dispatch(agent_id, "mtr.run", payload, opts) do
      notify({:mtr_run, agent_id, payload, opts})
      Application.get_env(:serviceradar_web_ng, :mtr_api_dispatch_result, {:ok, "cmd-mtr-1"})
    end

    def dispatch_bulk_mtr(agent_id, targets, opts) do
      notify({:mtr_bulk, agent_id, targets, opts})
      Application.get_env(:serviceradar_web_ng, :mtr_api_dispatch_result, {:ok, "cmd-mtr-bulk-1"})
    end

    defp notify(msg) do
      if pid = Application.get_env(:serviceradar_web_ng, :mtr_api_test_pid) do
        send(pid, msg)
      end
    end
  end

  setup do
    previous_bus = Application.get_env(:serviceradar_web_ng, :mtr_command_bus)
    Application.put_env(:serviceradar_web_ng, :mtr_command_bus, MtrBusStub)
    Application.put_env(:serviceradar_web_ng, :mtr_api_test_pid, self())

    on_exit(fn ->
      restore_env(:mtr_command_bus, previous_bus)
      Application.delete_env(:serviceradar_web_ng, :mtr_api_test_pid)
      Application.delete_env(:serviceradar_web_ng, :mtr_api_dispatch_result)
    end)

    :ok
  end

  test "unauthenticated, static API keys, read-only keys, and viewers are rejected" do
    prev_api_auth = Application.get_env(:serviceradar_web_ng, :api_auth)
    Application.put_env(:serviceradar_web_ng, :api_auth, api_keys: ["static-mtr-key"])
    on_exit(fn -> restore_env(:api_auth, prev_api_auth) end)

    payload = %{"agent_id" => "agent-01", "target" => "192.0.2.10", "protocol" => "icmp"}

    assert json_response(post(build_conn(), ~p"/api/v1/diagnostics/mtr", payload), 401)

    assert build_conn()
           |> put_req_header("x-api-key", "static-mtr-key")
           |> post(~p"/api/v1/diagnostics/mtr", payload)
           |> json_response(401)

    operator = operator_user_fixture()
    {_rec, read_key} = api_key(operator, "read")

    assert build_conn()
           |> put_req_header("x-api-key", read_key)
           |> post(~p"/api/v1/diagnostics/mtr", payload)
           |> json_response(403)
           |> Map.get("error") == "insufficient_scope"

    viewer = viewer_user_fixture()

    assert build_conn()
           |> log_in_api_user(viewer)
           |> put_req_header("content-type", "application/json")
           |> post(~p"/api/v1/diagnostics/mtr", payload)
           |> json_response(403)
  end

  test "operator dispatches single and bulk MTR and SRQL targets enforce EntityAccess" do
    operator = operator_user_fixture()
    base_conn = log_in_api_user(build_conn(), operator)
    conn = put_req_header(base_conn, "content-type", "application/json")

    for ct <- ["application/x-www-form-urlencoded", "multipart/form-data; boundary=xyz"] do
      resp =
        base_conn
        |> put_req_header("content-type", ct)
        |> post(~p"/api/v1/diagnostics/mtr", %{"agent_id" => "agent-01", "target" => "192.0.2.10"})

      assert resp.status in 400..499
    end

    refute_received {:mtr_run, _, _, _}

    single =
      conn
      |> post(~p"/api/v1/diagnostics/mtr", %{
        "agent_id" => "agent-01",
        "target" => "192.0.2.10",
        "protocol" => "udp"
      })
      |> json_response(202)

    assert single["data"]["command_id"] == "cmd-mtr-1"
    assert single["data"]["protocol"] == "udp"
    assert_received {:mtr_run, "agent-01", %{"target" => "192.0.2.10", "protocol" => "udp"}, opts}
    assert opts[:actor].id == operator.id

    invalid_proto =
      conn
      |> post(~p"/api/v1/diagnostics/mtr", %{
        "agent_id" => "agent-01",
        "target" => "192.0.2.10",
        "protocol" => "gre"
      })
      |> json_response(400)

    assert invalid_proto["error"] == "invalid_protocol"

    bulk =
      conn
      |> post(~p"/api/v1/diagnostics/mtr/bulk", %{
        "agent_id" => "agent-01",
        "targets" => ["192.0.2.10", "192.0.2.11"],
        "protocol" => "tcp",
        "tcp_port" => 443,
        "execution_profile" => "balanced",
        "concurrency" => 16
      })
      |> json_response(202)

    assert bulk["data"]["command_id"] == "cmd-mtr-bulk-1"
    assert bulk["data"]["target_count"] == 2
    assert_received {:mtr_bulk, "agent-01", ["192.0.2.10", "192.0.2.11"], bulk_opts}
    assert bulk_opts[:tcp_port] == 443
    assert bulk_opts[:execution_profile] == "balanced"

    for {body, code} <- [
          {%{"targets" => ["192.0.2.10", %{"x" => 1}]}, "invalid_targets"},
          {%{"targets" => "192.0.2.10"}, "invalid_targets"},
          {%{"targets" => ["192.0.2.10"], "target_query" => "ip:192.0.2.10"}, "invalid_targets"},
          {%{"target_query" => %{"q" => "x"}}, "invalid_target_query"},
          {%{"targets" => ["192.0.2.10"], "protocol" => "icmp", "tcp_port" => %{}}, "invalid_tcp_port"},
          {%{"targets" => ["192.0.2.10"], "tcp_port" => 443}, "invalid_tcp_port"},
          {%{"targets" => ["192.0.2.10"], "protocol" => "udp", "tcp_port" => 443}, "invalid_tcp_port"},
          {%{"targets" => ["192.0.2.10"], "protcol" => "tcp"}, "unknown_fields"},
          {%{"targets" => ["192.0.2.10"], "protocol" => ""}, "invalid_protocol"},
          {%{"targets" => ["192.0.2.10"], "execution_profile" => nil}, "invalid_execution_profile"},
          {%{"targets" => ["192.0.2.10"], "concurrency" => ""}, "invalid_concurrency"},
          {%{"targets" => ["192.0.2.10"], "concurrency" => 1_000}, "invalid_concurrency"},
          {%{"targets" => ["192.0.2.10"], "max_hops" => nil}, "invalid_max_hops"},
          {%{"targets" => nil}, "invalid_targets"},
          {%{"targets" => Enum.map(1..5_001, &"host#{&1}.example.com")}, "invalid_targets"},
          {%{"target_query" => ""}, "invalid_target_query"},
          {%{}, "missing_targets"}
        ] do
      assert conn
             |> post(~p"/api/v1/diagnostics/mtr/bulk", Map.put(body, "agent_id", "agent-01"))
             |> json_response(400)
             |> Map.get("error") == code
    end

    refute_received {:mtr_bulk, _, _, _}

    # Query params are ignored; non-object JSON is rejected
    assert conn
           |> post("/api/v1/diagnostics/mtr?agent_id=agent-01&target=192.0.2.10", %{})
           |> json_response(400)
           |> Map.get("error") == "missing_agent"

    assert conn
           |> post(~p"/api/v1/diagnostics/mtr", "[1]")
           |> json_response(400)
           |> Map.get("error") == "invalid_request"

    # Operators do not hold observability.cases.view
    forbidden_srql =
      conn
      |> post(~p"/api/v1/diagnostics/mtr/bulk", %{
        "agent_id" => "agent-01",
        "target_query" => "in:cases"
      })
      |> json_response(403)

    assert forbidden_srql["error"] == "forbidden"
  end

  test "an agent with sessions in more than one partition is a conflict, not a dispatch failure" do
    Application.put_env(
      :serviceradar_web_ng,
      :mtr_api_dispatch_result,
      {:error, {:agent_partition_ambiguous, "agent-01"}}
    )

    conn =
      build_conn() |> log_in_api_user(operator_user_fixture()) |> put_req_header("content-type", "application/json")

    for {path, body} <- [
          {~p"/api/v1/diagnostics/mtr", %{"agent_id" => "agent-01", "target" => "192.0.2.10"}},
          {~p"/api/v1/diagnostics/mtr/bulk", %{"agent_id" => "agent-01", "targets" => ["192.0.2.10"]}}
        ] do
      assert conn |> post(path, body) |> json_response(409) |> Map.get("error") == "agent_partition_ambiguous"
    end
  end

  test "mobile scope reaches mobile MTR endpoints and enforces live permission revocation" do
    operator = operator_user_fixture()
    {_grant, tokens} = sign_in(operator, installation())

    resp =
      build_conn()
      |> put_req_header("authorization", "Bearer #{tokens.access_token}")
      |> put_req_header("content-type", "application/json")
      |> post(~p"/api/mobile/v1/diagnostics/mtr", %{
        "agent_id" => "agent-01",
        "target" => "192.0.2.10",
        "protocol" => "icmp"
      })
      |> json_response(202)

    assert resp["data"]["command_id"] == "cmd-mtr-1"

    User.update_role!(operator, %{role: :viewer}, actor: system_actor())

    revoked =
      build_conn()
      |> put_req_header("authorization", "Bearer #{tokens.access_token}")
      |> put_req_header("content-type", "application/json")
      |> post(~p"/api/mobile/v1/diagnostics/mtr/bulk", %{
        "agent_id" => "agent-01",
        "targets" => ["192.0.2.10"]
      })
      |> json_response(403)

    assert revoked["error"] == "forbidden"
  end

  defp api_key(user, scope) do
    token =
      "sr_mtr_#{System.unique_integer([:positive])}_" <> Base.url_encode64(:crypto.strong_rand_bytes(16), padding: false)

    record =
      ApiToken
      |> Ash.Changeset.for_create(:create, %{name: "MTR Key", user_id: user.id, scope: scope, token: token},
        actor: SystemActor.system(:mtr_api_test)
      )
      |> Ash.create!(actor: SystemActor.system(:mtr_api_test))

    {record, token}
  end

  defp restore_env(key, nil), do: Application.delete_env(:serviceradar_web_ng, key)
  defp restore_env(key, val), do: Application.put_env(:serviceradar_web_ng, key, val)
end
