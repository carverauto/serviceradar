defmodule ServiceRadar.TelemetryWriter.StateOwners.InventoryFrames do
  @moduledoc """
  Validate the full replacement before the inventory transaction. An empty
  protobuf list is authoritative only inside a matching, dated snapshot.
  """

  alias Serviceradar.Collector.V1.NodeSnapshot
  alias ServiceRadar.Edge.Projectors.K8sPublicEndpoints
  alias Serviceradar.Edge.V1.K8sPublicEndpointsSnapshotV1

  @nodes "serviceradar.k8s_nodes.v1"
  @endpoints "serviceradar.k8s_public_endpoints.v1"

  def nodes(input) do
    with {:ok, %NodeSnapshot{schema_version: @nodes} = snap} <- decode(input, NodeSnapshot),
         true <- valid?(input, snap),
         count when is_integer(count) <- snap.node_count,
         true <- count == length(snap.nodes) and count == field(input, :node_count),
         true <- Enum.all?(snap.nodes, &valid_node?(&1, snap.cluster_id)) do
      {:ok,
       %{
         "cluster_id" => snap.cluster_id,
         "generated_at" => snap.generated_at,
         "nodes" => Enum.map(snap.nodes, &node_map/1)
       }}
    else
      _ -> {:error, :invalid_k8s_node_snapshot}
    end
  end

  def endpoints(input) do
    with {:ok, %K8sPublicEndpointsSnapshotV1{schema_version: @endpoints, agent_id: ""} = snap} <-
           decode(input, K8sPublicEndpointsSnapshotV1),
         true <- valid?(input, snap),
         count when is_integer(count) <- snap.endpoint_count,
         true <- count == length(snap.endpoints) and count == field(input, :endpoint_count),
         true <- Enum.all?(snap.endpoints, &valid_endpoint?(&1, snap.cluster_id)),
         {:ok, headers} <- source_headers(input) do
      {:ok,
       %{data: K8sPublicEndpoints.snapshot_payload(snap, nil), metadata: %{headers: headers}}}
    else
      _ -> {:error, :invalid_k8s_public_endpoints_snapshot}
    end
  end

  defp valid_node?(node, cluster) do
    String.trim(node.name) != "" and node.cluster_id in ["", cluster]
  end

  defp valid_endpoint?(ep, cluster) do
    ep.port in 1..65_535 and ep.cluster_id in ["", cluster] and
      (String.trim(ep.ip) != "" or String.trim(ep.hostname) != "")
  end

  defp valid?(input, snap) do
    case DateTime.from_iso8601(snap.generated_at) do
      {:ok, timestamp, _offset} ->
        String.trim(snap.cluster_id) != "" and field(input, :cluster_id) == snap.cluster_id and
          field(input, :snapshot_at_ns) == DateTime.to_unix(timestamp, :microsecond) * 1_000

      _ ->
        false
    end
  end

  defp node_map(node) do
    node
    |> Map.from_struct()
    |> Map.delete(:__unknown_fields__)
    |> Map.new(fn {key, value} -> {Atom.to_string(key), value} end)
  end

  defp source_headers(input) do
    case {field(input, :source), field(input, :ingest_partition)} do
      {"direct", ""} ->
        {:ok, []}

      {"agent:" <> id = identity, partition}
      when id != "" and is_binary(partition) and partition != "" ->
        {:ok,
         [
           {"sr-ingest-identity", identity},
           {"sr-agent-id", id},
           {"sr-partition", partition}
         ]}

      _ ->
        {:error, :incomplete_agent_provenance}
    end
  end

  defp decode(input, module) do
    case field(input, :snapshot_proto) do
      <<_, _::binary>> = frame -> {:ok, module.decode(frame)}
      _ -> {:error, :missing_snapshot}
    end
  rescue
    _ in [Protobuf.DecodeError, ArgumentError, FunctionClauseError, MatchError] ->
      {:error, :invalid_snapshot}
  end

  defp field(map, key), do: Map.get(map, key, Map.get(map, Atom.to_string(key)))
end
