defmodule ServiceRadar.Edge.Projectors.MapperRoutingSnapshot do
  @moduledoc """
  Projects `serviceradar.mapper.routing.snapshot` v1 edge records into
  `ServiceRadar.Routing.SnapshotIngestor.ingest_payload/2`.
  """

  @behaviour ServiceRadar.Edge.Projector

  alias ServiceRadar.Edge.Compression
  alias ServiceRadar.Edge.Projectors.DiscoveryCommon
  alias Serviceradar.Edge.V1.AddonRecordV1
  alias Serviceradar.Edge.V1.EdgeRecordV1
  alias ServiceRadar.Edge.WireDecode
  alias ServiceRadar.Routing.SnapshotIngestor

  @expected_kind "mapper_routing_snapshot"

  @impl true
  def decode(
        %EdgeRecordV1{
          source_authorization: nil,
          payload_family: :EDGE_RECORD_PAYLOAD_FAMILY_RECORD_BATCH_V1
        } = record
      ) do
    with {:ok, body} <- Compression.inner_payload(record),
         {:ok, %AddonRecordV1{} = env} <- WireDecode.decode_addon_record(body),
         :ok <-
           DiscoveryCommon.check(
             String.trim(env.addon_id || "") == @expected_kind,
             :mapper_routing_snapshot_invalid_kind
           ),
         :ok <-
           DiscoveryCommon.check(
             DiscoveryCommon.present?(env.addon_version),
             :mapper_routing_snapshot_no_version
           ),
         :ok <-
           DiscoveryCommon.check(
             DiscoveryCommon.present?(env.instance),
             :mapper_routing_snapshot_no_device_uid
           ),
         :ok <-
           DiscoveryCommon.check(
             is_integer(env.seq) and env.seq > 0,
             :mapper_routing_snapshot_invalid_seq
           ),
         :ok <-
           DiscoveryCommon.check(
             record.projected_row_count == 1,
             :mapper_routing_snapshot_row_count
           ),
         :ok <-
           DiscoveryCommon.check(
             is_binary(env.payload) and byte_size(env.payload) > 0,
             :mapper_routing_snapshot_empty_payload
           ),
         :ok <- validate_json_envelope(env) do
      {:ok, env}
    end
  end

  def decode(%EdgeRecordV1{source_authorization: nil}), do: {:error, :unsupported_payload_family}
  def decode(%EdgeRecordV1{}), do: {:error, :mapper_routing_snapshot_source_authorization}

  @impl true
  def publish(%EdgeRecordV1{} = record, %AddonRecordV1{} = env, opts) do
    DiscoveryCommon.with_current_grant(
      record,
      fn _agent_id ->
        case SnapshotIngestor.ingest_payload(env.payload, opts) do
          :ok -> :ok
          {:error, :missing_device_uid} -> {:refused, :missing_device_uid}
          {:error, {:invalid_json, _}} -> {:refused, :invalid_routing_snapshot_json}
          {:error, reason} -> {:error, {:mapper_routing_snapshot_ingest_failed, reason}}
        end
      end,
      opts
    )
  end

  defp validate_json_envelope(%AddonRecordV1{instance: instance, payload: payload}) do
    case Jason.decode(payload) do
      {:ok, %{"device_uid" => dev_uid}} when is_binary(dev_uid) ->
        if String.trim(dev_uid) != "" and String.trim(dev_uid) == String.trim(instance) do
          :ok
        else
          {:error, :mapper_routing_snapshot_device_uid_mismatch}
        end

      _ ->
        {:error, :mapper_routing_snapshot_invalid_payload}
    end
  end
end
