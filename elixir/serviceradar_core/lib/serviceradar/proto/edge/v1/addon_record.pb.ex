defmodule Serviceradar.Edge.V1.AddonRecordV1 do
  @moduledoc false

  use Protobuf,
    full_name: "serviceradar.edge.v1.AddonRecordV1",
    protoc_gen_elixir_version: "0.16.0",
    syntax: :proto3

  field :addon_id, 1, type: :string, json_name: "addonId"
  field :addon_version, 2, type: :string, json_name: "addonVersion"
  field :instance, 3, type: :string
  field :seq, 4, type: :uint64
  field :payload, 5, type: :bytes
end
