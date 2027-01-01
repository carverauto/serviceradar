defmodule ServiceRadar.Edge.Projectors.MapperL2Inventory do
  @moduledoc """
  Projects `serviceradar.mapper.l2_inventory.snapshot` v1 edge records into
  `ServiceRadar.NetworkDiscovery.L2Inventory.SnapshotStore.ingest_payload/2`.
  """

  @behaviour ServiceRadar.Edge.Projector

  alias ServiceRadar.Edge.Compression
  alias ServiceRadar.Edge.Projectors.DiscoveryCommon
  alias Serviceradar.Edge.V1.AddonRecordV1
  alias Serviceradar.Edge.V1.EdgeRecordV1
  alias ServiceRadar.Edge.WireDecode
  alias ServiceRadar.NetworkDiscovery.L2Inventory.SnapshotStore

  @expected_kind "mapper_l2_inventory"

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
             :mapper_l2_inventory_invalid_kind
           ),
         :ok <-
           DiscoveryCommon.check(
             DiscoveryCommon.present?(env.addon_version),
             :mapper_l2_inventory_no_version
           ),
         :ok <-
           DiscoveryCommon.check(
             DiscoveryCommon.present?(env.instance),
             :mapper_l2_inventory_no_device_uid
           ),
         :ok <-
           DiscoveryCommon.check(
             is_integer(env.seq) and env.seq > 0,
             :mapper_l2_inventory_invalid_seq
           ),
         :ok <-
           DiscoveryCommon.check(
             record.projected_row_count == 1,
             :mapper_l2_inventory_row_count
           ),
         :ok <-
           DiscoveryCommon.check(
             is_binary(env.payload) and byte_size(env.payload) > 0,
             :mapper_l2_inventory_empty_payload
           ),
         :ok <- validate_json_envelope(env) do
      {:ok, env}
    end
  end

  def decode(%EdgeRecordV1{source_authorization: nil}), do: {:error, :unsupported_payload_family}
  def decode(%EdgeRecordV1{}), do: {:error, :mapper_l2_inventory_source_authorization}

  @impl true
  def publish(%EdgeRecordV1{} = record, %AddonRecordV1{} = env, opts) do
    DiscoveryCommon.with_current_grant(
      record,
      fn _agent_id ->
        case SnapshotStore.ingest_payload(env.payload, opts) do
          :ok -> :ok
          {:error, :invalid_l2_snapshot} -> {:refused, :invalid_l2_snapshot}
          {:error, {:invalid_json, _}} -> {:refused, :invalid_l2_snapshot_json}
          {:error, reason} -> {:error, {:mapper_l2_inventory_ingest_failed, reason}}
        end
      end,
      opts
    )
  end

  defp validate_json_envelope(%AddonRecordV1{instance: instance, payload: payload}) do
    case Jason.decode(payload) do
      {:ok, %{"device_uid" => dev_uid, "generation" => gen}}
      when is_binary(dev_uid) and is_integer(gen) and gen > 0 ->
        if String.trim(dev_uid) == String.trim(instance) do
          :ok
        else
          {:error, :mapper_l2_inventory_device_uid_mismatch}
        end

      _ ->
        {:error, :mapper_l2_inventory_invalid_payload}
    end
  end
end
