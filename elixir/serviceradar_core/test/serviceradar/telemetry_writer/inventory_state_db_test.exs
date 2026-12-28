defmodule ServiceRadar.TelemetryWriter.InventoryStateDbTest do
  use ServiceRadar.DataCase, async: false

  alias Opentelemetry.Proto.Common.V1.AnyValue
  alias Opentelemetry.Proto.Common.V1.ArrayValue
  alias Opentelemetry.Proto.Common.V1.KeyValue
  alias Opentelemetry.Proto.Common.V1.KeyValueList
  alias Serviceradar.Collector.V1.Node, as: InventoryNode
  alias Serviceradar.Collector.V1.NodeSnapshot
  alias Serviceradar.Edge.V1.K8sPublicEndpointsSnapshotV1
  alias Serviceradar.Edge.V1.K8sPublicEndpointV1
  alias ServiceRadar.Repo
  alias ServiceRadar.TelemetryWriter.StateOwners.InventoryAndTelemetryOwners.Persist
  alias ServiceRadar.TelemetryWriter.StateOwners.TrivyOwner
  alias ServiceRadar.TelemetryWriter.StateOwners.Wire
  alias ServiceRadar.TestSupport

  @moduletag :integration
  @time ~U[2030-01-01 00:00:00.123456Z]
  @ns DateTime.to_unix(@time, :nanosecond)

  setup_all do
    TestSupport.start_core!()
    :ok
  end

  setup do
    %{cluster: "example-#{Ecto.UUID.generate()}"}
  end

  test "only a newer complete frame can retire a node", %{cluster: cluster} do
    frame = %NodeSnapshot{
      schema_version: "serviceradar.k8s_nodes.v1",
      cluster_id: cluster,
      generated_at: DateTime.to_iso8601(@time),
      nodes: [%InventoryNode{name: "worker.example", internal_ip: "192.0.2.15", ready: true}],
      node_count: 1
    }

    state = %Wire.K8sNodeSnapshotInput{
      cluster_id: cluster,
      snapshot_at_ns: @ns,
      node_count: 1,
      snapshot_proto: NodeSnapshot.encode(frame)
    }

    assert {:ok, 1} = Persist.k8s_node_snapshot(state)

    next = %{
      frame
      | nodes: [],
        node_count: 0,
        generated_at: DateTime.to_iso8601(DateTime.shift(@time, second: 1))
    }

    later = %{
      state
      | snapshot_proto: NodeSnapshot.encode(next),
        snapshot_at_ns: @ns + 1_000_000_000
    }

    assert {:error, :invalid_k8s_node_snapshot} = Persist.k8s_node_snapshot(later)
    assert %{rows: [["worker.example", true]]} = current_nodes(cluster)
    assert {:ok, _} = Persist.k8s_node_snapshot(%{later | node_count: 0})
    assert {:ok, 0} = Persist.k8s_node_snapshot(state)
    assert %{rows: []} = current_nodes(cluster)
  end

  test "direct and attributed snapshots enforce ownership before replacing endpoints", %{
    cluster: cluster
  } do
    endpoint = %K8sPublicEndpointV1{
      ip: "192.0.2.10",
      port: 443,
      protocol: "TCP",
      namespace: "namespace-example",
      service_name: "service-example"
    }

    frame = %K8sPublicEndpointsSnapshotV1{
      schema_version: "serviceradar.k8s_public_endpoints.v1",
      cluster_id: cluster,
      generated_at: DateTime.to_iso8601(@time),
      endpoints: [endpoint],
      endpoint_count: 1
    }

    state = %Wire.K8sPublicEndpointsInput{
      cluster_id: cluster,
      source: "direct",
      snapshot_at_ns: @ns,
      endpoint_count: 1,
      snapshot_proto: K8sPublicEndpointsSnapshotV1.encode(frame)
    }

    assert {:ok, 1} = Persist.k8s_public_endpoints(state)

    next = %{
      frame
      | endpoints: [],
        endpoint_count: 0,
        generated_at: DateTime.to_iso8601(DateTime.shift(@time, second: 1))
    }

    later = %{
      state
      | snapshot_proto: K8sPublicEndpointsSnapshotV1.encode(next),
        endpoint_count: 0,
        snapshot_at_ns: @ns + 1_000_000_000,
        source: "agent:agent-example",
        ingest_partition: "example"
    }

    assert {:error, :k8s_inventory_cluster_binding_mismatch} = Persist.k8s_public_endpoints(later)

    assert %{rows: [["service-example", 443]]} =
             Repo.query!(
               "SELECT service_name,port FROM platform.public_endpoints_current WHERE cluster_id = $1 AND deleted_at IS NULL",
               [cluster]
             )
  end

  test "report bytes persist the nested fields and replay does not publish a second transition",
       %{cluster: cluster} do
    key = Ecto.UUID.generate()

    report = %{
      "report_kind" => "ConfigAuditReport",
      "cluster_id" => cluster,
      "namespace" => "namespace-example",
      "name" => "example",
      "observed_at" => DateTime.to_iso8601(@time),
      "summary" => %{"highCount" => 1},
      "report" => %{
        "report" => %{
          "checks" => [%{"checkID" => "EXAMPLE-1", "severity" => "HIGH", "success" => false}]
        }
      }
    }

    state = %Wire.TrivyReportInput{
      report_key: key,
      observation_id: Ecto.UUID.generate(),
      cluster_id: cluster,
      report_kind: "ConfigAuditReport",
      observed_at_ns: @ns,
      namespace: "namespace-example",
      finding_count: 1,
      severity_id: 4,
      report_fields: encode_report_fields(report)
    }

    caller = self()

    opts = [
      envelope: %{source_subject: "trivy.report.configaudit"},
      publish_transition_fn: fn _, event ->
        send(caller, {:transition, event.id})
        {:ok, :puback}
      end
    ]

    assert {:ok, %{transition: :new, transition_event_id: id}} = TrivyOwner.apply(state, opts)
    assert_received {:transition, ^id}
    assert {:ok, %{transition: :none}} = TrivyOwner.apply(state, opts)
    refute_received {:transition, _}

    assert %{rows: [[^report, 1]]} =
             Repo.query!(
               """
               SELECT r.raw_payload, (SELECT count(*) FROM platform.trivy_findings f WHERE f.event_uuid = r.event_uuid)
               FROM platform.trivy_reports r WHERE r.event_uuid = $1
               """,
               [Ecto.UUID.dump!(key)]
             )
  end

  defp current_nodes(cluster) do
    Repo.query!(
      "SELECT name,ready FROM platform.k8s_nodes_current WHERE cluster_id = $1 AND deleted_at IS NULL",
      [cluster]
    )
  end

  defp encode_report_fields(map) do
    KeyValueList.encode(%KeyValueList{values: encode_kvs(map)})
  end

  defp encode_kvs(map) do
    map
    |> Enum.sort_by(fn {key, _} -> key end)
    |> Enum.map(fn {key, value} -> %KeyValue{key: key, value: encode_any(value)} end)
  end

  defp encode_any(s) when is_binary(s), do: %AnyValue{value: {:string_value, s}}
  defp encode_any(i) when is_integer(i), do: %AnyValue{value: {:int_value, i}}
  defp encode_any(b) when is_boolean(b), do: %AnyValue{value: {:bool_value, b}}

  defp encode_any(map) when is_map(map),
    do: %AnyValue{value: {:kvlist_value, %KeyValueList{values: encode_kvs(map)}}}

  defp encode_any(items) when is_list(items),
    do: %AnyValue{value: {:array_value, %ArrayValue{values: Enum.map(items, &encode_any/1)}}}
end
