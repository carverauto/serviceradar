defmodule ServiceRadarNVR.Recover do
  @moduledoc """
  Authenticated recovery of one interrupted block (`POST /v1/blocks/<block_id>/recover`).

  The request carries the fields of an ingest header: this member's storage UUID,
  its boot-pinned recovery generation and the identity and clock epoch Core
  reserved for the block. A block with committed fragments is repaired to the last
  one and sealed. A block whose verified journal commits no fragment holds no
  media, so its directory is removed. A sealed block is left as it is, so an exact
  retry returns the same receipt. A 503 is an unknown outcome: the gate may have
  closed, or the recovery reached its deadline, after the block changed.
  """

  alias ServiceRadarNVR.Blocks
  alias ServiceRadarNVR.Capacity
  alias ServiceRadarNVR.IngestStream
  alias ServiceRadarRecordingControl.RecoveryGate
  alias ServiceRadarRecordingMetadata.CanonicalJSON
  alias ServiceRadarRecordingMetadata.Descriptor

  @request_timeout_ms 35_000

  def request_timeout_ms, do: @request_timeout_ms

  @doc "Validate and execute one recovery request; returns the HTTP status and response body."
  def run(config, block_id, body) do
    result =
      with true <- Blocks.valid_id?(block_id) || {:error, :block_not_found},
           {:ok, identity} <- decode(config, block_id, body),
           :ok <- RecoveryGate.check(config.recovery_gate),
           {:ok, outcome} <- Capacity.finish_block(block_id, identity),
           :ok <- RecoveryGate.check(config.recovery_gate) do
        {:ok, outcome}
      end

    response(result, config, block_id)
  end

  defp decode(config, block_id, body) do
    with {:ok, identity, clock} <- IngestStream.decode_header(body, config),
         true <- block_key(identity) == block_id do
      {:ok, Map.put(identity, :clock, clock)}
    else
      _ -> {:error, :invalid_recover_request}
    end
  end

  defp block_key(identity),
    do: Descriptor.block_key(Map.new(identity, fn {key, value} -> {Atom.to_string(key), value} end))

  defp response({:ok, outcome}, config, block_id) do
    receipt = %{
      "version" => 1,
      "status" => Atom.to_string(outcome),
      "storage_id" => config.storage_id,
      "block_id" => block_id
    }

    case CanonicalJSON.encode(receipt) do
      {:ok, bytes} -> {200, bytes}
      _ -> {503, %{error: "recover_unavailable"}}
    end
  end

  defp response({:error, :invalid_recover_request}, _config, _block_id), do: {400, %{error: "invalid_recover_request"}}
  defp response({:error, :block_not_found}, _config, _block_id), do: {404, %{error: "block_not_found"}}
  defp response({:error, :block_active}, _config, _block_id), do: {409, %{error: "block_active"}}
  defp response({:error, :block_reclaimed}, _config, _block_id), do: {409, %{error: "block_reclaimed"}}

  # A journal or media file that fails verification can never seal.
  defp response({:error, reason}, _config, _block_id) do
    if Blocks.read_error(reason, :descriptor) == :block_not_sealed,
      do: {409, %{error: "block_unrecoverable"}},
      else: {503, %{error: "recover_unavailable"}}
  end
end
