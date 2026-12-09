defmodule ServiceRadarWebNGWeb.McpTopologyGraphProtocolTest do
  use ExUnit.Case, async: false

  alias ServiceRadar.NetworkDiscovery.TopologyGraph
  alias ServiceRadar.NetworkDiscovery.TopologyGraph.GraphStore
  alias ServiceRadar.Security.RateLimiter
  alias ServiceRadarWebNG.Mcp

  @moduletag :db_free

  defmodule StubGraphStore do
    @moduledoc false
    @behaviour GraphStore

    @impl true
    def writable?, do: true
    @impl true
    def upsert_interfaces(_), do: :ok
    @impl true
    def upsert_links(_), do: :ok
    @impl true
    def upsert_managed_by(_, _), do: :ok
    @impl true
    def upsert_mtr_path(_), do: :ok
    @impl true
    def upsert_risk_summary(_, _), do: :ok
    @impl true
    def project_config_facts(_), do: :ok
    @impl true
    def prune_stale(_, _), do: :ok
    @impl true
    def upsert_external_topology(_, _), do: {:ok, %{}}
    @impl true
    def upsert_external_status(_, _), do: :ok
    @impl true
    def prune_stale_external(_, _), do: {:ok, 0}

    @impl true
    def blast_radius(seed, _opts) do
      {:ok,
       %{
         "seed_id" => seed,
         "max_hops" => 4,
         "truncated" => false,
         "internal_devices" => [%{"id" => "sr:edge-01", "kind" => "Device"}],
         "prefixes" => [%{"id" => "198.51.100.0/24", "kind" => "Prefix"}],
         "external_nodes" => [%{"id" => "saas:api.example", "kind" => "SaasTarget"}],
         "edges" => []
       }}
    end

    @impl true
    def shared_fate_spofs(_opts) do
      {:ok, [%{"id" => "ixp:64512", "kind" => "IXP", "target_count" => 3, "device_count" => 2}]}
    end

    @impl true
    def customer_cone_impact(asn, _opts) do
      {:ok,
       %{
         "asn_id" => to_string(asn),
         "prefixes" => [%{"id" => "203.0.113.0/24", "rpki_state" => "valid"}],
         "impacted_devices" => [%{"id" => "sr:edge-01"}],
         "edges" => []
       }}
    end

    @impl true
    def multi_hop_trace(query, _opts) do
      {:ok,
       %{
         "src_id" => query[:from],
         "dst_id" => query[:to],
         "found" => true,
         "hops" => 2,
         "nodes" => [%{"id" => query[:from]}, %{"id" => "transit:192.0.2.1"}, %{"id" => query[:to]}],
         "edges" => []
       }}
    end

    @impl true
    def egress_topology(_opts),
      do: {:ok, %{"max_hops" => 4, "truncated" => false, "egress_devices" => [], "external_nodes" => [], "edges" => []}}
  end

  defmodule McpGraphTestPlug do
    @moduledoc false
    use Plug.Builder

    alias Ash.PlugHelpers
    alias Plug.Parsers
    alias ServiceRadarWebNG.Accounts.Scope
    alias ServiceRadarWebNGWeb.Plugs.McpAshContext
    alias ServiceRadarWebNGWeb.Plugs.McpRequirePermission

    plug(Parsers, parsers: [:json], pass: ["application/json"], json_decoder: Jason)
    plug(:inject_scope)
    plug(McpRequirePermission)
    plug(McpAshContext)

    plug(AshAi.Mcp.Router,
      otp_app: :serviceradar_web_ng,
      tools: Mcp.v1_tools(),
      mcp_resources: Mcp.v1_resources(),
      protocol_version_statement: "2025-03-26",
      mcp_name: "serviceradar",
      tool_argument_transformer: &Mcp.wrap_tool_arguments/3,
      instructions: Mcp.instructions()
    )

    defp inject_scope(conn, _opts) do
      perms =
        conn
        |> get_req_header("x-test-permissions")
        |> List.first("")
        |> String.split(",", trim: true)
        |> MapSet.new()

      user = %{
        id: "00000000-0000-4000-8000-000000000099",
        email: "mcp-graph@example.com",
        role: :viewer,
        role_profile_id: nil,
        permissions: perms
      }

      scope = Scope.for_user(user, permissions: perms)

      conn
      |> assign(:current_scope, scope)
      |> assign(:oauth_client_id, "serviceradar-mcp")
      |> PlugHelpers.set_actor(user)
    end
  end

  defmodule DisposableHorizonPlug do
    @moduledoc false
    @behaviour Plug

    import Plug.Conn

    @impl true
    def init(opts), do: opts

    @impl true
    def call(conn, opts) do
      {:ok, raw_body, conn} = read_body(conn)
      decoded = if raw_body == "", do: %{}, else: Jason.decode!(raw_body)
      auth = conn |> get_req_header("authorization") |> List.first()

      {test_pid, mode} = Agent.get(opts[:state], & &1)

      if is_pid(test_pid) do
        send(test_pid, {
          :horizon_mcp_wire_request,
          %{
            method: conn.method,
            path: conn.request_path,
            query_string: conn.query_string,
            auth: auth,
            body: decoded
          }
        })
      end

      {status, resp_body} =
        case {mode, conn.method, conn.request_path} do
          {:not_found, _, _} ->
            {404, %{"error" => "not_found"}}

          {:ok, "POST", "/api/v1/egress/shared-fate"} ->
            {200,
             %{
               "coverage" => "complete",
               "nodes_truncated" => false,
               "nodes" => [
                 %{
                   "id" => "ixp:64512",
                   "kind" => "IXP",
                   "targets" => ["t1", "t2", "t3"],
                   "upstream_asns" => [64_512]
                 },
                 %{
                   "id" => "ixp:64513",
                   "kind" => "IXP",
                   "targets" => ["t1", "t2"],
                   "upstream_asns" => [64_513]
                 }
               ],
               "targets" => []
             }}

          {:ok, "POST", "/api/v1/egress/customer-cone"} ->
            {200,
             %{
               "customer_asns" => [64_513],
               "truncated" => false,
               "asns" => [%{"asn" => 64_512, "coverage" => "complete"}]
             }}
        end

      conn
      |> put_resp_content_type("application/json")
      |> send_resp(status, Jason.encode!(resp_body))
    end
  end

  setup_all do
    {:ok, _} = Application.ensure_all_started(:plug)
    {:ok, _} = Application.ensure_all_started(:telemetry)
    {:ok, _} = Application.ensure_all_started(:bandit)
    {:ok, _} = Application.ensure_all_started(:req)

    if is_nil(Process.whereis(RateLimiter)) do
      start_supervised!(RateLimiter)
    end

    horizon_state = start_supervised!({Agent, fn -> {nil, :ok} end}, id: :horizon_mcp_state)

    horizon_server =
      start_supervised!(
        {Bandit, plug: {DisposableHorizonPlug, state: horizon_state}, ip: {127, 0, 0, 1}, port: 0, startup_log: false},
        id: :live_mcp_horizon_bandit
      )

    {:ok, {{127, 0, 0, 1}, horizon_port}} = ThousandIsland.listener_info(horizon_server)

    server =
      start_supervised!(
        {Bandit, plug: McpGraphTestPlug, ip: {127, 0, 0, 1}, port: 0, startup_log: false},
        id: :live_mcp_graph_bandit
      )

    {:ok, {{127, 0, 0, 1}, port}} = ThousandIsland.listener_info(server)
    %{mcp_url: "http://127.0.0.1:#{port}", horizon_port: horizon_port, horizon_state: horizon_state}
  end

  setup %{horizon_port: horizon_port, horizon_state: horizon_state} do
    prev_mcp = Application.get_env(:serviceradar_web_ng, :mcp_enabled)
    prev_graph = Application.get_env(:serviceradar_core, TopologyGraph)
    prev_resolver = Application.get_env(:serviceradar_web_ng, :horizon_proxy_upstream_resolver)
    prev_client = Application.get_env(:serviceradar_web_ng, :horizon_proxy_http_client)
    prev_scope = Application.get_env(:serviceradar_web_ng, :horizon_egress_scope_loader)

    test_pid = self()
    Agent.update(horizon_state, fn _ -> {test_pid, :ok} end)

    Application.put_env(:serviceradar_web_ng, :mcp_enabled, true)
    Application.put_env(:serviceradar_core, TopologyGraph, graph_store: StubGraphStore)

    Application.put_env(:serviceradar_web_ng, :horizon_proxy_upstream_resolver, fn ->
      {:ok, %{base_url: "https://api.horizon.serviceradar.cloud", api_key: "hrz_proto_test"}}
    end)

    Application.put_env(:serviceradar_web_ng, :horizon_egress_scope_loader, fn ->
      %{
        asns: [64_512, 64_513],
        prefixes: ["203.0.113.0/24"],
        addresses: ["203.0.113.1"],
        devices_by_asn: %{64_512 => ["sr:edge-01"], 64_513 => ["sr:edge-02"]},
        devices_by_prefix: %{}
      }
    end)

    Application.put_env(:serviceradar_web_ng, :horizon_proxy_http_client, fn req_opts ->
      uri = URI.parse(req_opts[:url])
      local_uri = %{uri | scheme: "http", host: "127.0.0.1", port: horizon_port}
      Req.request(Keyword.put(req_opts, :url, URI.to_string(local_uri)))
    end)

    on_exit(fn ->
      restore_env(:mcp_enabled, prev_mcp)
      restore_env(:horizon_proxy_upstream_resolver, prev_resolver)
      restore_env(:horizon_proxy_http_client, prev_client)
      restore_env(:horizon_egress_scope_loader, prev_scope)

      if is_nil(prev_graph) do
        Application.delete_env(:serviceradar_core, TopologyGraph)
      else
        Application.put_env(:serviceradar_core, TopologyGraph, prev_graph)
      end
    end)

    :ok
  end

  test "exposes topology_blast_radius schema and executes all 4 reasoning modes over JSON-RPC with real Horizon HTTP", %{
    mcp_url: mcp_url
  } do
    perms = ["settings.mcp.manage", "observability.events.view"]

    tools_resp = post_mcp!(mcp_url, perms, %{"jsonrpc" => "2.0", "id" => 1, "method" => "tools/list"})
    tools = tools_resp.body["result"]["tools"]
    graph_tool = Enum.find(tools, &(&1["name"] == "topology_blast_radius"))
    assert graph_tool

    props = get_in(graph_tool, ["inputSchema", "properties", "input", "properties"]) || %{}
    assert props["mode"]["type"] == "string"
    assert props["seed"]["type"] == "string"
    assert props["max_hops"]["type"] == "integer"

    # Local graph modes
    for {args, expected_mode} <- [
          {%{"mode" => "blast_radius", "seed" => "asn:64512", "max_hops" => 4}, "blast_radius"},
          {%{"mode" => "multi_hop_trace", "seed" => "sr:edge-01", "target" => "saas:api.example"}, "multi_hop_trace"}
        ] do
      resp = call_tool!(mcp_url, perms, "topology_blast_radius", args)
      assert resp.status == 200
      assert resp.body["result"]["isError"] != true
      decoded = decode_tool_text!(resp)
      assert decoded["mode"] == expected_mode
    end

    refute_received {:horizon_mcp_wire_request, _}

    # Horizon-served shared_fate_spofs: verifies real wire payload, limit truncation, and internal device mapping
    spof_resp =
      call_tool!(mcp_url, perms, "topology_blast_radius", %{
        "mode" => "shared_fate_spofs",
        "min_targets" => 3,
        "limit" => 1
      })

    assert spof_resp.status == 200
    assert spof_resp.body["result"]["isError"] != true
    spof_decoded = decode_tool_text!(spof_resp)
    assert spof_decoded["mode"] == "shared_fate_spofs"
    assert spof_decoded["count"] == 1
    assert spof_decoded["truncated"] == true

    assert [%{"id" => "ixp:64512", "devices" => ["sr:edge-01"], "device_count" => 1, "target_count" => 3}] =
             spof_decoded["spofs"]

    assert_receive {:horizon_mcp_wire_request, spof_wire}
    assert spof_wire.method == "POST"
    assert spof_wire.path == "/api/v1/egress/shared-fate"
    assert spof_wire.query_string == ""
    assert spof_wire.auth == "Bearer hrz_proto_test"
    assert spof_wire.body == %{"asns" => [64_512, 64_513], "min_targets" => 3}

    # Horizon-served customer_cone: clamps max_hops 9 -> max_depth 8 and limit 999 -> 200 over real HTTP
    cone_resp =
      call_tool!(mcp_url, perms, "topology_blast_radius", %{
        "mode" => "customer_cone",
        "seed" => "asn:64512",
        "max_hops" => 9,
        "limit" => 999
      })

    assert cone_resp.status == 200
    assert cone_resp.body["result"]["isError"] != true
    cone_decoded = decode_tool_text!(cone_resp)
    assert cone_decoded["mode"] == "customer_cone"
    assert cone_decoded["asn_id"] == "asn:64512"
    assert cone_decoded["max_hops"] == 8

    assert cone_decoded["impacted_devices"] == [
             %{"id" => "sr:edge-01", "kind" => "Device"},
             %{"id" => "sr:edge-02", "kind" => "Device"}
           ]

    assert_receive {:horizon_mcp_wire_request, cone_wire}
    assert cone_wire.method == "POST"
    assert cone_wire.path == "/api/v1/egress/customer-cone"
    assert cone_wire.query_string == ""
    assert cone_wire.auth == "Bearer hrz_proto_test"
    assert cone_wire.body == %{"asns" => [64_512], "max_depth" => 8, "limit" => 200}
  end

  test "enforces Horizon unavailability, out-of-scope seed, scope failure, and local fallback over JSON-RPC", %{
    mcp_url: mcp_url,
    horizon_state: horizon_state
  } do
    perms = ["settings.mcp.manage", "observability.events.view"]

    # Out-of-scope customer_cone seed is rejected before calling Horizon.
    out_of_scope_resp =
      call_tool!(mcp_url, perms, "topology_blast_radius", %{
        "mode" => "customer_cone",
        "seed" => "asn:64599"
      })

    assert out_of_scope_resp.status == 200
    assert out_of_scope_resp.body["result"]["isError"] == true
    assert tool_text!(out_of_scope_resp) =~ "seed_outside_egress_scope"
    refute_received {:horizon_mcp_wire_request, _}

    # Older Horizon returning HTTP 404 yields horizon_endpoint_unavailable (never empty results).
    Agent.update(horizon_state, fn {pid, _} -> {pid, :not_found} end)

    for args <- [
          %{"mode" => "shared_fate_spofs"},
          %{"mode" => "customer_cone", "seed" => "asn:64512"}
        ] do
      resp = call_tool!(mcp_url, perms, "topology_blast_radius", args)
      assert resp.status == 200
      assert resp.body["result"]["isError"] == true
      assert tool_text!(resp) =~ "horizon_endpoint_unavailable"
      assert_receive {:horizon_mcp_wire_request, _}
    end

    Agent.update(horizon_state, fn {pid, _} -> {pid, :ok} end)

    # Egress scope load failure yields egress_scope_unavailable (never empty spofs: []) without hitting Horizon.
    Application.put_env(:serviceradar_web_ng, :horizon_egress_scope_loader, fn ->
      {:error, :cnpg_unavailable}
    end)

    for args <- [
          %{"mode" => "shared_fate_spofs"},
          %{"mode" => "customer_cone", "seed" => "asn:64512"}
        ] do
      resp = call_tool!(mcp_url, perms, "topology_blast_radius", args)
      assert resp.status == 200
      assert resp.body["result"]["isError"] == true
      assert tool_text!(resp) =~ "egress_scope_unavailable"
      refute_received {:horizon_mcp_wire_request, _}
    end

    # When Horizon is not configured, Horizon modes fail with horizon_not_configured (without loading scope)
    # while local blast_radius and multi_hop_trace continue succeeding.
    test_pid = self()

    Application.put_env(:serviceradar_web_ng, :horizon_proxy_upstream_resolver, fn ->
      {:error, :not_configured}
    end)

    Application.put_env(:serviceradar_web_ng, :horizon_egress_scope_loader, fn ->
      send(test_pid, :unexpected_mcp_scope_load)
      %{asns: [64_512]}
    end)

    for args <- [
          %{"mode" => "shared_fate_spofs"},
          %{"mode" => "customer_cone", "seed" => "asn:64512"}
        ] do
      resp = call_tool!(mcp_url, perms, "topology_blast_radius", args)
      assert resp.status == 200
      assert resp.body["result"]["isError"] == true
      assert tool_text!(resp) =~ "horizon_not_configured"
    end

    refute_received :unexpected_mcp_scope_load
    refute_received {:horizon_mcp_wire_request, _}

    for {args, expected_mode} <- [
          {%{"mode" => "blast_radius", "seed" => "asn:64512"}, "blast_radius"},
          {%{"mode" => "multi_hop_trace", "seed" => "sr:edge-01", "target" => "saas:api.example"}, "multi_hop_trace"}
        ] do
      resp = call_tool!(mcp_url, perms, "topology_blast_radius", args)
      assert resp.status == 200
      assert resp.body["result"]["isError"] != true
      assert decode_tool_text!(resp)["mode"] == expected_mode
    end
  end

  test "denies topology_blast_radius without observability.events.view over JSON-RPC", %{
    mcp_url: mcp_url
  } do
    perms = ["settings.mcp.manage", "observability.traces.view"]

    for args <- [
          %{"mode" => "blast_radius", "seed" => "asn:64512"},
          %{"mode" => "shared_fate_spofs"},
          %{"mode" => "customer_cone", "seed" => "asn:64512"}
        ] do
      resp = call_tool!(mcp_url, perms, "topology_blast_radius", args)
      assert resp.status == 200
      assert resp.body["result"]["isError"] == true
      assert tool_text!(resp) =~ "forbidden"
    end

    refute_received {:horizon_mcp_wire_request, _}
  end

  defp call_tool!(url, perms, name, arguments) do
    post_mcp!(url, perms, %{
      "jsonrpc" => "2.0",
      "id" => System.unique_integer([:positive]),
      "method" => "tools/call",
      "params" => %{"name" => name, "arguments" => arguments}
    })
  end

  defp tool_text!(resp) do
    resp.body |> get_in(["result", "content"]) |> hd() |> Map.fetch!("text")
  end

  defp decode_tool_text!(resp) do
    resp |> tool_text!() |> Jason.decode!()
  end

  defp post_mcp!(url, perms, payload) do
    Req.post!(url,
      json: payload,
      headers: [
        {"accept", "application/json"},
        {"x-test-permissions", Enum.join(perms, ",")}
      ],
      retry: false
    )
  end

  defp restore_env(key, nil), do: Application.delete_env(:serviceradar_web_ng, key)
  defp restore_env(key, value), do: Application.put_env(:serviceradar_web_ng, key, value)
end
