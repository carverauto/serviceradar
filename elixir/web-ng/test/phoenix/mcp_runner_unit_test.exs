defmodule ServiceRadarWebNG.McpRunnerUnitTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Ash.Error.Action.InvalidArgument
  alias ServiceRadar.NetworkDiscovery.TopologyGraph
  alias ServiceRadar.NetworkDiscovery.TopologyGraph.GraphStore
  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNG.Mcp.Runner
  alias ServiceRadarWebNG.TestSupport.McpSRQLTranslationProbe
  alias ServiceRadarWebNGWeb.SRQL.Builder

  @moduletag :db_free

  defmodule ResourceProbe do
    @moduledoc false
    @behaviour ServiceRadarWebNG.SRQLBehaviour

    alias ServiceRadarSRQL.Native
    alias ServiceRadarWebNG.SRQL
    alias ServiceRadarWebNG.SRQL.FleetQuery
    alias ServiceRadarWebNG.SRQL.ResourceContext

    @uid "sr:00000000-0000-4000-8000-0000000000d1"
    @row_id "00000000-0000-4000-8000-000000000001"
    @time_keys %{"events" => "time", "logs" => "timestamp", "alerts" => "triggered_at"}

    def device_uid, do: @uid

    @impl true
    def query_request(%{"query" => query, "scope" => scope} = request) do
      with {:ok, %{"read_model" => %{"kind" => "resource_context", "entity" => entity}} = translation} <-
             query |> Native.translate(request["limit"], request["cursor"], nil, nil) |> SRQL.decode_translation() do
        translation
        |> Map.merge(%{"_scope" => scope, "_deadline" => :infinity})
        |> ResourceContext.execute(&source(entity, &1), &reader/2, &FleetQuery.assignments/2, :infinity)
      end
    end

    defp source(entity, %{"pagination" => pagination}) do
      at = ago(10)

      reference =
        if entity == "logs", do: %{"resource_attributes" => %{"device_uid" => @uid}}, else: %{"device_uid" => @uid}

      row = Map.merge(%{"id" => @row_id, @time_keys[entity] => at}, reference)
      {:ok, %{"results" => [row], "pagination" => pagination, "schema" => %{"columns" => Map.keys(row)}}}
    end

    defp reader("in:devices " <> _, _opts) do
      device = %{
        "uid" => @uid,
        "is_active" => true,
        "last_seen_time" => ago(1),
        "availability_state" => "available",
        "availability_changed_at" => ago(5),
        "availability_conflict" => false
      }

      {:ok, %{"results" => [device], "pagination" => %{"next_cursor" => nil}}}
    end

    defp reader("in:device_availability_history " <> _, _opts) do
      transition = %{
        "authority_class" => "active_probe",
        "device_uid" => @uid,
        "changed_at" => ago(5),
        "from_state" => "unavailable",
        "to_state" => "available",
        "conflict" => false
      }

      {:ok, %{"results" => [transition], "pagination" => %{"next_cursor" => nil}}}
    end

    defp reader(_statement, _opts), do: {:ok, %{"results" => [], "pagination" => %{"next_cursor" => nil}}}

    defp ago(minutes) do
      DateTime.utc_now() |> DateTime.shift(minute: -minutes) |> DateTime.truncate(:second) |> DateTime.to_iso8601()
    end
  end

  defmodule FakeGraphStore do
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
    def blast_radius(seed, opts) do
      send(self(), {:graph_blast_radius, seed, opts})
      {:ok, %{"seed_id" => seed, "internal_devices" => [%{"id" => "sr:edge-01"}], "edges" => []}}
    end

    @impl true
    def multi_hop_trace(query, opts) do
      send(self(), {:graph_multi_hop_trace, query, opts})
      {:ok, %{"found" => true, "hops" => 2, "nodes" => [], "edges" => []}}
    end

    @impl true
    def egress_topology(_opts),
      do: {:ok, %{"max_hops" => 4, "truncated" => false, "egress_devices" => [], "external_nodes" => [], "edges" => []}}
  end

  setup do
    previous = Application.get_env(:serviceradar_web_ng, :srql_module)
    prev_client = Application.get_env(:serviceradar_web_ng, :horizon_proxy_http_client)
    prev_resolver = Application.get_env(:serviceradar_web_ng, :horizon_proxy_upstream_resolver)
    prev_scope_loader = Application.get_env(:serviceradar_web_ng, :horizon_egress_scope_loader)
    prev_graph = Application.get_env(:serviceradar_core, TopologyGraph)
    Application.put_env(:serviceradar_web_ng, :srql_module, McpSRQLTranslationProbe)

    on_exit(fn ->
      restore_env(:srql_module, previous)
      restore_env(:horizon_proxy_http_client, prev_client)
      restore_env(:horizon_proxy_upstream_resolver, prev_resolver)
      restore_env(:horizon_egress_scope_loader, prev_scope_loader)

      if is_nil(prev_graph) do
        Application.delete_env(:serviceradar_core, TopologyGraph)
      else
        Application.put_env(:serviceradar_core, TopologyGraph, prev_graph)
      end
    end)
  end

  test "resource discovery and continued execution require source and inventory access" do
    Application.put_env(:serviceradar_web_ng, :srql_module, ResourceProbe)
    caller = fn grants -> %{context: %{scope: %Scope{permissions: MapSet.new(grants)}}} end

    for entity <- ~w(events alerts logs) do
      permission = "observability.#{entity}.view"
      allowed = caller.([permission, "devices.view"])
      lookup = %{arguments: %{entity: entity}}
      assert {:ok, catalog} = Runner.get_srql_catalog(lookup, allowed)

      assert %{
               "token" => "context:resource",
               "output" => "json",
               "shape" => "rows",
               "max_limit" => 20,
               "field" => "resource_context",
               "version" => 1
             } = catalog["entities"][entity]["resource_context"]

      query = entity |> Builder.default_state() |> Map.put("context", "resource") |> Builder.build()

      assert {:ok, %{"pagination" => %{"limit" => 20, "next_cursor" => cursor} = pagination} = first} =
               Runner.execute_srql(%{arguments: %{query: query}}, allowed)

      assert {200, %{"pagination" => ^pagination} = json_first} = json_api(allowed, %{"query" => query})
      Enum.each([first, json_first], &assert_projection(&1, entity))
      assert is_binary(cursor)
      next = %{arguments: %{query: query, cursor: cursor}}

      assert {:ok, %{"pagination" => %{"limit" => 20} = page} = continued} = Runner.execute_srql(next, allowed)
      assert {200, %{"pagination" => ^page} = json_next} = json_api(allowed, %{"query" => query, "cursor" => cursor})
      Enum.each([continued, json_next], &assert_projection(&1, entity))
      assert is_binary(page["prev_cursor"])
      refute page["next_cursor"] == cursor

      for revoked <- [caller.([permission]), caller.(["devices.view"])] do
        assert {:ok, restricted} = Runner.get_srql_catalog(lookup, revoked)
        refute restricted["entities"][entity]["resource_context"]
        refute restricted["version"] == catalog["version"]
        assert {:error, %InvalidArgument{message: "forbidden"}} = Runner.execute_srql(next, revoked)
        assert {403, %{"error" => "forbidden"}} = json_api(revoked, %{"query" => query, "cursor" => cursor})
      end
    end
  end

  defp assert_projection(%{"results" => [%{"resource_context" => context}]}, entity) do
    uid = ResourceProbe.device_uid()

    assert %{
             "version" => 1,
             "resolution" => "resolved",
             "basis" => "direct_device",
             "identity_observed_at" => observed,
             "subject" => %{"kind" => "device", "uid" => ^uid, "available" => true},
             "evidence" => evidence
           } = context

    assert is_binary(observed)
    assert context["identity_observations"] == %{"subject_last_seen_at" => observed}
    refute observed == context["subject"]["observed_at"]

    assert %{
             "coverage" => "complete",
             "reasons" => [],
             "items" => [%{"state" => "available", "previous_state" => "unavailable", "relationship" => "same_device"}]
           } = evidence["transitions"]

    assert Map.has_key?(evidence, "alerts") == (entity == "alerts")
    refute Map.has_key?(context, "source_links")
  end

  defp json_api(%{context: %{scope: scope}}, params) do
    conn =
      :post
      |> Plug.Test.conn("/api/query", params)
      |> Plug.Conn.assign(:current_scope, scope)
      |> ServiceRadarWebNGWeb.Api.QueryController.execute(params)

    {conn.status, Jason.decode!(conn.resp_body)}
  end

  test "execute_srql uses an in-query limit unless the tool limit is explicitly set" do
    context = %{context: %{scope: %{permissions: MapSet.new(["devices.view"])}}}

    cases = [
      {%{query: "in:devices limit:3"}, 3},
      {%{query: "in:devices limit:3", limit: nil}, 3},
      {%{query: "in:devices limit:3", limit: 2}, 2},
      {%{query: "in:devices limit:3", limit: 10_000}, 500}
    ]

    for {arguments, expected_limit} <- cases do
      input = %{arguments: arguments}

      assert {:ok, %{"pagination" => %{"limit" => ^expected_limit}}} =
               Runner.execute_srql(input, context)
    end
  end

  test "execute_srql continues a signed page only while the caller has access" do
    allowed = %{context: %{scope: %Scope{permissions: MapSet.new(["devices.view"])}}}
    denied = %{context: %{scope: %Scope{permissions: MapSet.new(["observability.logs.view"])}}}
    args = %{query: "in:devices limit:2"}

    assert {:ok, %{"pagination" => %{"next_cursor" => cursor}}} = Runner.execute_srql(%{arguments: args}, allowed)
    assert is_binary(cursor)
    next = %{arguments: Map.put(args, :cursor, cursor)}

    assert {:error, %InvalidArgument{message: "forbidden"}} = Runner.execute_srql(next, denied)
    assert {:ok, %{"pagination" => page}} = Runner.execute_srql(next, allowed)
    assert is_binary(page["prev_cursor"])
    refute page["next_cursor"] == cursor
  end

  test "episode, event trigger, and alert trigger queries enforce RBAC and translate through MCP" do
    events_reader = %{context: %{scope: %Scope{permissions: MapSet.new(["observability.events.view"])}}}
    alerts_reader = %{context: %{scope: %Scope{permissions: MapSet.new(["observability.alerts.view"])}}}
    metrics_only = %{context: %{scope: %Scope{permissions: MapSet.new(["observability.metrics.view"])}}}

    for query <- [
          "in:anomaly_episodes detector:drift status:open sort:last_seen_at:desc limit:5",
          "in:anomaly_transitions episode_uid:example-episode sort:observed_at:asc limit:5",
          ~s(in:events episode_uid:"example-episode" time:last_7d limit:5),
          ~s(in:events source_event_id:"00000000-0000-4000-8000-000000000001" time:last_7d limit:5)
        ] do
      input = %{arguments: %{query: query}}
      assert {:error, %InvalidArgument{message: "forbidden"}} = Runner.execute_srql(input, metrics_only)
      assert {:error, %InvalidArgument{message: "forbidden"}} = Runner.execute_srql(input, alerts_reader)
      assert {:ok, %{"pagination" => %{"limit" => 5}}} = Runner.execute_srql(input, events_reader)
    end

    for query <- [
          ~s|in:alerts event_id:"00000000-0000-4000-8000-000000000002" time:last_7d limit:5|,
          ~s|in:alerts event_id:"00000000-0000-4000-8000-000000000002" stats:count() as n by severity limit:5|
        ] do
      input = %{arguments: %{query: query}}
      assert {:error, %InvalidArgument{message: "forbidden"}} = Runner.execute_srql(input, metrics_only)
      assert {:error, %InvalidArgument{message: "forbidden"}} = Runner.execute_srql(input, events_reader)
      assert {:ok, %{"pagination" => %{"limit" => 5}}} = Runner.execute_srql(input, alerts_reader)
    end
  end

  test "execute_srql translates the catalog-advertised mtr_traces entity" do
    context = %{
      context: %{scope: %{permissions: MapSet.new(["observability.traces.view"])}}
    }

    input = %{
      arguments: %{
        query: "in:mtr_traces time:last_1h sort:time:desc limit:1"
      }
    }

    assert {:ok, %{"pagination" => %{"limit" => 1}}} =
             Runner.execute_srql(input, context)
  end

  test "execute_srql refuses an unknown entity and a quoted escape of a gated one" do
    context = %{context: %{scope: %{permissions: MapSet.new(["observability.logs.view"])}}}

    for query <- ["in:not_a_real_entity_zzz", ~S(in:"dev\ices" limit:1)] do
      assert {:error, %InvalidArgument{message: "forbidden"}} =
               Runner.execute_srql(%{arguments: %{query: query}}, context)
    end
  end

  test "execute_srql enforces RBAC on Horizon entities" do
    events_ctx = %{context: %{scope: %Scope{permissions: MapSet.new(["observability.events.view"])}}}
    traces_ctx = %{context: %{scope: %Scope{permissions: MapSet.new(["observability.traces.view"])}}}

    for query <- [
          "in:horizon_outages status:active limit:5",
          "in:horizon_bgp kind:hijack limit:5",
          "in:horizon_zombies status:active limit:5",
          "in:horizon_isp_accountability limit:5"
        ] do
      assert {:error, %InvalidArgument{message: "forbidden"}} =
               Runner.execute_srql(%{arguments: %{query: query}}, traces_ctx)
    end

    assert {:error, %InvalidArgument{message: "forbidden"}} =
             Runner.execute_srql(%{arguments: %{query: "in:horizon_paths target_id:t1 limit:5"}}, events_ctx)
  end

  test "horizon_intel_lookup enforces observability.events.view RBAC" do
    denied_ctx = %{context: %{scope: %Scope{permissions: MapSet.new(["observability.traces.view"])}}}

    assert {:error, %InvalidArgument{message: "forbidden"}} =
             Runner.horizon_intel_lookup(%{arguments: %{asn: 13_335}}, denied_ctx)
  end

  test "horizon_intel_lookup validates inputs and forwards through HorizonProxy" do
    events_ctx = %{context: %{scope: %Scope{permissions: MapSet.new(["observability.events.view"])}}}

    assert {:error, %InvalidArgument{message: msg}} =
             Runner.horizon_intel_lookup(%{arguments: %{}}, events_ctx)

    assert msg =~ "at least one of asn, prefix, or ip"

    assert {:error, %InvalidArgument{message: msg}} =
             Runner.horizon_intel_lookup(%{arguments: %{prefix: "not-a-cidr"}}, events_ctx)

    assert msg =~ "CIDR"

    Application.put_env(:serviceradar_web_ng, :horizon_proxy_upstream_resolver, fn ->
      {:ok, %{base_url: "https://api.horizon.serviceradar.cloud", api_key: "hrz_test_key"}}
    end)

    Application.put_env(:serviceradar_web_ng, :horizon_proxy_http_client, fn req_opts ->
      send(self(), {:horizon_intel_req, req_opts})

      {:ok,
       %Req.Response{
         status: 200,
         headers: %{"content-type" => ["application/json"]},
         body: Jason.encode!(%{"asn" => 13_335, "as_org" => "Cloudflare, Inc.", "rpki_status" => "valid"})
       }}
    end)

    assert {:ok, %{"asn" => 13_335, "as_org" => "Cloudflare, Inc.", "rpki_status" => "valid"}} =
             Runner.horizon_intel_lookup(
               %{arguments: %{asn: 13_335, prefix: "1.1.1.0/24", ip: "1.1.1.1"}},
               events_ctx
             )

    assert_receive {:horizon_intel_req, req_opts}
    assert req_opts[:method] == :get

    assert req_opts[:url] ==
             "https://api.horizon.serviceradar.cloud/api/v1/intel/lookup?asn=13335&ip=1.1.1.1&prefix=1.1.1.0%2F24"
  end

  test "topology_blast_radius enforces RBAC, validates scalars, and clamps bounds" do
    denied_ctx = %{context: %{scope: %Scope{permissions: MapSet.new(["observability.traces.view"])}}}
    events_ctx = %{context: %{scope: %Scope{permissions: MapSet.new(["observability.events.view"])}}}
    Application.put_env(:serviceradar_core, TopologyGraph, graph_store: FakeGraphStore)

    assert {:error, %InvalidArgument{message: "forbidden"}} =
             Runner.topology_blast_radius(%{arguments: %{mode: "blast_radius", seed: "asn:64512"}}, denied_ctx)

    assert {:error, %InvalidArgument{message: msg}} =
             Runner.topology_blast_radius(%{arguments: %{mode: "invalid_mode"}}, events_ctx)

    assert msg =~ "mode must be one of"

    assert {:error, %InvalidArgument{message: seed_msg}} =
             Runner.topology_blast_radius(
               %{arguments: %{mode: "blast_radius", seed: "bad\"seed\\injection"}},
               events_ctx
             )

    assert seed_msg =~ "invalid seed"

    assert {:ok, %{"mode" => "blast_radius", "seed_id" => "asn:64512"}} =
             Runner.topology_blast_radius(
               %{arguments: %{mode: "blast_radius", seed: "asn:64512", max_hops: 99, limit: 999}},
               events_ctx
             )

    assert_receive {:graph_blast_radius, "asn:64512", opts}
    assert opts[:max_hops] == 8
    assert opts[:limit] == 200

    # Without Horizon configured, blast_radius and multi_hop_trace stay local while
    # shared_fate_spofs and customer_cone return horizon_not_configured without loading scope.
    Application.put_env(:serviceradar_web_ng, :horizon_proxy_upstream_resolver, fn ->
      {:error, :not_configured}
    end)

    Application.put_env(:serviceradar_web_ng, :horizon_egress_scope_loader, fn ->
      send(self(), :unexpected_scope_load)
      %{asns: [64_500]}
    end)

    assert {:error, %InvalidArgument{message: "horizon_not_configured"}} =
             Runner.topology_blast_radius(%{arguments: %{mode: "shared_fate_spofs"}}, events_ctx)

    assert {:error, %InvalidArgument{message: "horizon_not_configured"}} =
             Runner.topology_blast_radius(
               %{arguments: %{mode: "customer_cone", seed: "asn:64500"}},
               events_ctx
             )

    refute_received :unexpected_scope_load

    assert {:ok, %{"mode" => "multi_hop_trace", "found" => true}} =
             Runner.topology_blast_radius(
               %{arguments: %{mode: "multi_hop_trace", seed: "sr:edge-01"}},
               events_ctx
             )

    assert_receive {:graph_multi_hop_trace, _, _}

    # With Horizon configured, shared_fate_spofs and customer_cone call Horizon through
    # HorizonProxy, clamp out-of-range MCP inputs, and map results to internal devices.
    Application.put_env(:serviceradar_web_ng, :horizon_proxy_upstream_resolver, fn ->
      {:ok, %{base_url: "https://api.horizon.serviceradar.cloud", api_key: "hrz_test_key"}}
    end)

    Application.put_env(:serviceradar_web_ng, :horizon_egress_scope_loader, fn ->
      %{
        asns: [64_500, 64_501],
        prefixes: ["198.51.100.0/24"],
        addresses: ["198.51.100.10"],
        devices_by_asn: %{64_500 => ["sr:edge-01"], 64_501 => ["sr:edge-02"]},
        devices_by_prefix: %{}
      }
    end)

    Application.put_env(:serviceradar_web_ng, :horizon_proxy_http_client, fn req_opts ->
      send(self(), {:horizon_egress_req, req_opts})

      case req_opts[:url] do
        "https://api.horizon.serviceradar.cloud/api/v1/egress/shared-fate" ->
          {:ok,
           %Req.Response{
             status: 200,
             headers: %{"content-type" => ["application/json"]},
             body:
               Jason.encode!(%{
                 "coverage" => "complete",
                 "nodes_truncated" => false,
                 "nodes" => [
                   %{
                     "id" => "ixp:14",
                     "kind" => "IXP",
                     "targets" => ["t1", "t2", "t3"],
                     "upstream_asns" => [64_500]
                   }
                 ],
                 "targets" => []
               })
           }}

        "https://api.horizon.serviceradar.cloud/api/v1/egress/customer-cone" ->
          {:ok,
           %Req.Response{
             status: 200,
             headers: %{"content-type" => ["application/json"]},
             body:
               Jason.encode!(%{
                 "customer_asns" => [64_501],
                 "truncated" => false,
                 "asns" => [%{"asn" => 64_500, "coverage" => "complete"}]
               })
           }}
      end
    end)

    assert {:ok, %{"mode" => "shared_fate_spofs", "count" => 1, "spofs" => [spof]}} =
             Runner.topology_blast_radius(
               %{arguments: %{mode: "shared_fate_spofs", min_targets: 3, limit: 999}},
               events_ctx
             )

    assert spof["id"] == "ixp:14"
    assert spof["devices"] == ["sr:edge-01"]
    assert spof["device_count"] == 1
    assert spof["target_count"] == 3
    assert_receive {:horizon_egress_req, spof_req}
    assert Jason.decode!(spof_req[:body]) == %{"asns" => [64_500, 64_501], "min_targets" => 3}

    assert {:ok,
            %{
              "mode" => "customer_cone",
              "asn_id" => "asn:64500",
              "max_hops" => 8,
              "impacted_devices" => [%{"id" => "sr:edge-01"}, %{"id" => "sr:edge-02"}]
            }} =
             Runner.topology_blast_radius(
               %{arguments: %{mode: "customer_cone", seed: "asn:64500", max_hops: 9, limit: 20}},
               events_ctx
             )

    assert_receive {:horizon_egress_req, cone_req}

    assert Jason.decode!(cone_req[:body]) == %{
             "asns" => [64_500],
             "max_depth" => 8,
             "limit" => 20
           }

    # customer_cone rejects a seed outside the deployment's egress ASNs without calling Horizon.
    assert {:error, %InvalidArgument{message: "seed_outside_egress_scope"}} =
             Runner.topology_blast_radius(
               %{arguments: %{mode: "customer_cone", seed: "asn:64599"}},
               events_ctx
             )

    refute_received {:horizon_egress_req, _}

    # Egress scope load failures return egress_scope_unavailable (never empty spofs: []).
    Application.put_env(:serviceradar_web_ng, :horizon_egress_scope_loader, fn ->
      {:error, :cnpg_unavailable}
    end)

    capture_log(fn ->
      assert {:error, %InvalidArgument{message: "egress_scope_unavailable"}} =
               Runner.topology_blast_radius(%{arguments: %{mode: "shared_fate_spofs"}}, events_ctx)

      assert {:error, %InvalidArgument{message: "egress_scope_unavailable"}} =
               Runner.topology_blast_radius(
                 %{arguments: %{mode: "customer_cone", seed: "asn:64500"}},
                 events_ctx
               )
    end)

    refute_received {:horizon_egress_req, _}

    Application.put_env(:serviceradar_web_ng, :horizon_egress_scope_loader, fn ->
      %{
        asns: [64_500, 64_501],
        prefixes: ["198.51.100.0/24"],
        addresses: ["198.51.100.10"],
        devices_by_asn: %{64_500 => ["sr:edge-01"], 64_501 => ["sr:edge-02"]},
        devices_by_prefix: %{}
      }
    end)

    # Older Horizon lacking /api/v1/egress/* returns horizon_endpoint_unavailable (never empty).
    Application.put_env(:serviceradar_web_ng, :horizon_proxy_http_client, fn _req_opts ->
      {:ok, %Req.Response{status: 404, headers: %{}, body: "not found"}}
    end)

    assert {:error, %InvalidArgument{message: "horizon_endpoint_unavailable"}} =
             Runner.topology_blast_radius(%{arguments: %{mode: "shared_fate_spofs"}}, events_ctx)

    assert {:error, %InvalidArgument{message: "horizon_endpoint_unavailable"}} =
             Runner.topology_blast_radius(
               %{arguments: %{mode: "customer_cone", seed: "asn:64500"}},
               events_ctx
             )

    for valid_v6 <- ["::1", "::/0", "::ffff:192.0.2.1"] do
      assert {:ok, %{"mode" => "blast_radius", "seed_id" => ^valid_v6}} =
               Runner.topology_blast_radius(
                 %{arguments: %{mode: "blast_radius", seed: valid_v6}},
                 events_ctx
               )

      assert_receive {:graph_blast_radius, ^valid_v6, _}
    end

    for bad_seed <- ["::1\" ) {", "::1/999", "::evil", "sr:bad\nnode", "sr:bad node", "sr:bad{node}"] do
      assert {:error, %InvalidArgument{message: bad_msg}} =
               Runner.topology_blast_radius(
                 %{arguments: %{mode: "blast_radius", seed: bad_seed}},
                 events_ctx
               )

      assert bad_msg =~ "invalid seed"
    end
  end

  defp restore_env(key, nil), do: Application.delete_env(:serviceradar_web_ng, key)
  defp restore_env(key, value), do: Application.put_env(:serviceradar_web_ng, key, value)
end
