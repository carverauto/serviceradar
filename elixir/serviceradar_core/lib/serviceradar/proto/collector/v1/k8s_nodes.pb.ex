defmodule Serviceradar.Collector.V1.NodeSnapshot do
  @moduledoc false

  use Protobuf,
    full_name: "serviceradar.collector.v1.NodeSnapshot",
    protoc_gen_elixir_version: "0.16.0",
    syntax: :proto3

  field :schema_version, 1, type: :string, json_name: "schemaVersion"
  field :cluster_id, 2, type: :string, json_name: "clusterId"
  field :generated_at, 3, type: :string, json_name: "generatedAt"
  field :nodes, 4, repeated: true, type: Serviceradar.Collector.V1.Node
  field :node_count, 5, proto3_optional: true, type: :uint32, json_name: "nodeCount"
end

defmodule Serviceradar.Collector.V1.Node do
  @moduledoc false

  use Protobuf,
    full_name: "serviceradar.collector.v1.Node",
    protoc_gen_elixir_version: "0.16.0",
    syntax: :proto3

  field :cluster_id, 1, type: :string, json_name: "clusterId"
  field :name, 2, type: :string
  field :uid, 3, type: :string
  field :role, 4, type: :string
  field :ready, 5, type: :bool
  field :ready_reason, 6, type: :string, json_name: "readyReason"
  field :ready_message, 7, type: :string, json_name: "readyMessage"
  field :unschedulable, 8, type: :bool
  field :internal_ip, 9, type: :string, json_name: "internalIp"
  field :external_ip, 10, type: :string, json_name: "externalIp"
  field :kubelet_version, 11, type: :string, json_name: "kubeletVersion"
  field :os_image, 12, type: :string, json_name: "osImage"
  field :observed_at, 13, type: :string, json_name: "observedAt"
end
