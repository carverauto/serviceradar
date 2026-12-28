defmodule ServiceRadar.TelemetryWriter.InventoryFramesTest do
  use ExUnit.Case, async: true

  alias Serviceradar.Collector.V1.Node, as: InventoryNode
  alias Serviceradar.Collector.V1.NodeSnapshot
  alias Serviceradar.Edge.V1.K8sEndpointTargetV1
  alias Serviceradar.Edge.V1.K8sPublicEndpointsSnapshotV1
  alias Serviceradar.Edge.V1.K8sPublicEndpointV1
  alias ServiceRadar.EventWriter.Processors.K8sPublicEndpoints
  alias ServiceRadar.TelemetryWriter.StateOwners.InventoryFrames
  alias ServiceRadar.TelemetryWriter.StateOwners.TrivyOwner.ReportRows
  alias ServiceRadar.TelemetryWriter.StateOwners.Wire

  @cluster "cluster-example"
  @time "2030-01-01T00:00:00.123456789Z"
  @ns 1_893_456_000_123_456_000

  test "node membership includes false flags and distinguishes absence from an empty snapshot" do
    node = %InventoryNode{name: "worker.example", internal_ip: "192.0.2.10", unschedulable: true}
    input = nodes([node])

    assert {:ok, %{"nodes" => [row]}} = InventoryFrames.nodes(input)

    assert %{
             "name" => "worker.example",
             "internal_ip" => "192.0.2.10",
             "ready" => false,
             "unschedulable" => true
           } = row

    refute Map.has_key?(row, "__unknown_fields__")
    assert {:ok, %{"nodes" => []}} = InventoryFrames.nodes(nodes([]))

    for invalid <- [
          %{input | node_count: 2},
          %{input | snapshot_at_ns: @ns + 1_000},
          %{input | cluster_id: "different-example"},
          %{input | snapshot_proto: <<10, 8, 65>>},
          %{input | snapshot_proto: <<>>, node_count: 0},
          %{input | snapshot_proto: "{}"},
          nodes([%{node | cluster_id: "different-example"}]),
          nodes([%InventoryNode{}]),
          nodes([], node_count: nil),
          nodes([], node_count: 1),
          nodes([node], node_count: nil),
          nodes([], schema_version: "unsupported"),
          nodes([], generated_at: "invalid")
        ] do
      assert {:error, :invalid_k8s_node_snapshot} = InventoryFrames.nodes(invalid)
    end
  end

  test "endpoint details and provenance reach the existing cluster binding check" do
    target = %K8sEndpointTargetV1{ip: "192.0.2.22", port: 8080, ready: false}

    endpoint = %K8sPublicEndpointV1{
      ip: "192.0.2.21",
      port: 443,
      protocol: "TCP",
      annotations: %{"example.com/key" => "value"},
      endpoint_targets: [target]
    }

    direct = endpoints([endpoint])
    assert {:ok, %{data: %{"endpoints" => [row]}} = message} = InventoryFrames.endpoints(direct)

    assert %{
             "endpoint_targets" => [%{"port" => 8080, "ready" => false}],
             "annotations" => %{"example.com/key" => "value"}
           } = row

    assert %{source: %{mode: :direct}} = K8sPublicEndpoints.parse_message(message)

    agent = %{direct | source: "agent:agent-example", ingest_partition: "example"}
    assert {:ok, msg} = InventoryFrames.endpoints(agent)

    assert %{source: %{mode: :agent, agent_id: "agent-example", partition_id: "example"}} =
             K8sPublicEndpoints.parse_message(msg)

    assert {:ok, %{data: %{"endpoints" => []}}} = InventoryFrames.endpoints(endpoints([]))

    hostname_only = %K8sPublicEndpointV1{hostname: "ingress.example", port: 443, protocol: "TCP"}

    assert {:ok, %{data: %{"endpoints" => [%{"hostname" => "ingress.example", "port" => 443}]}}} =
             InventoryFrames.endpoints(endpoints([hostname_only]))
  end

  test "reject incomplete attribution, inconsistent headers and invalid endpoint rows" do
    input = endpoints([])

    for invalid <- [
          %{input | source: "agent:agent-example"},
          %{input | source: "agent:", ingest_partition: "example"},
          %{input | ingest_partition: "example"},
          %{input | source: ""},
          %{input | endpoint_count: 1},
          %{input | snapshot_proto: nodes([]).snapshot_proto},
          %{input | snapshot_proto: <<10, 4>>},
          endpoints([], endpoint_count: nil),
          endpoints([], endpoint_count: 1),
          endpoints([%K8sPublicEndpointV1{ip: "192.0.2.21", port: 443}], endpoint_count: nil),
          endpoints([], agent_id: "unexpected"),
          endpoints([%K8sPublicEndpointV1{ip: "192.0.2.21", port: 0}]),
          endpoints([%K8sPublicEndpointV1{port: 443}]),
          endpoints([%K8sPublicEndpointV1{ip: " ", hostname: "\t", port: 443}]),
          endpoints([
            %K8sPublicEndpointV1{ip: "192.0.2.21", port: 443, cluster_id: "other-example"}
          ])
        ] do
      assert {:error, :invalid_k8s_public_endpoints_snapshot} = InventoryFrames.endpoints(invalid)
    end
  end

  test "report storage rejects non-protobuf and truncated fields before opening a transaction" do
    key = Ecto.UUID.generate()

    for invalid <- ["{}", <<10, 1, 10>>, ""] do
      input = %Wire.TrivyReportInput{report_key: key, report_fields: invalid}
      assert {:error, :invalid_field_list} = ReportRows.upsert(input, __MODULE__)
    end
  end

  defp nodes(rows, overrides \\ []) do
    snapshot =
      struct!(
        %NodeSnapshot{
          schema_version: "serviceradar.k8s_nodes.v1",
          cluster_id: @cluster,
          generated_at: @time,
          nodes: rows,
          node_count: length(rows)
        },
        overrides
      )

    %Wire.K8sNodeSnapshotInput{
      cluster_id: @cluster,
      snapshot_at_ns: @ns,
      snapshot_proto: NodeSnapshot.encode(snapshot),
      node_count: length(rows)
    }
    |> Wire.K8sNodeSnapshotInput.encode()
    |> Wire.K8sNodeSnapshotInput.decode()
  end

  defp endpoints(rows, overrides \\ []) do
    snapshot =
      struct!(
        %K8sPublicEndpointsSnapshotV1{
          schema_version: "serviceradar.k8s_public_endpoints.v1",
          cluster_id: @cluster,
          generated_at: @time,
          endpoints: rows,
          endpoint_count: length(rows)
        },
        overrides
      )

    %Wire.K8sPublicEndpointsInput{
      cluster_id: @cluster,
      source: "direct",
      snapshot_at_ns: @ns,
      snapshot_proto: K8sPublicEndpointsSnapshotV1.encode(snapshot),
      endpoint_count: length(rows)
    }
    |> Wire.K8sPublicEndpointsInput.encode()
    |> Wire.K8sPublicEndpointsInput.decode()
  end
end
