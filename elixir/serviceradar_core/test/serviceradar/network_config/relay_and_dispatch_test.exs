defmodule ServiceRadar.NetworkConfig.RelayAndDispatchTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.NetworkConfig.RelayConsumer
  alias ServiceRadar.NetworkConfig.ReturnDispatcher

  test "reassembles chunked relay frames and verifies SHA-256" do
    body = "hostname edge01.example.net\n" <> String.duplicate("interface Eth1\n", 200)
    part1 = binary_part(body, 0, div(byte_size(body), 2))
    part2 = binary_part(body, byte_size(part1), byte_size(body) - byte_size(part1))
    hash = :sha256 |> :crypto.hash(body) |> Base.encode16(case: :lower)

    chunk0 = %{
      "schema" => "serviceradar.ncm_record.v1",
      "return_id" => "ncm-ret-1",
      "operation" => "backup",
      "device_uid" => "sr:edge01",
      "config_kind" => "running",
      "vendor_syntax" => "arista_eos",
      "status" => "succeeded",
      "trace_redacted" => "<secret_redacted>",
      "chunk_index" => 0,
      "total_chunks" => 2,
      "total_sha256" => hash,
      "data_b64" => Base.encode64(part1)
    }

    chunk1 = %{chunk0 | "chunk_index" => 1, "data_b64" => Base.encode64(part2)}

    assert {:pending, buf} = RelayConsumer.ingest_chunk(%{}, chunk0)
    assert {:ok, result, %{}} = RelayConsumer.ingest_chunk(buf, chunk1)
    assert result["body"] == body
    assert result["return_id"] == "ncm-ret-1"
    assert result["trace_redacted"] == "<secret_redacted>"
  end

  test "rejects chunk reassembly on SHA-256 mismatch" do
    chunk = %{
      "schema" => "serviceradar.ncm_record.v1",
      "return_id" => "ncm-ret-bad",
      "device_uid" => "sr:edge01",
      "chunk_index" => 0,
      "total_chunks" => 1,
      "total_sha256" => String.duplicate("0", 64),
      "data_b64" => Base.encode64("tampered")
    }

    assert {:error, :sha256_mismatch, %{}} = RelayConsumer.ingest_chunk(%{}, chunk)
  end

  test "return dispatcher enforces 64 KiB cap and sets required addressing headers" do
    parent = self()

    publisher = fn subject, payload, headers ->
      send(parent, {:published, subject, payload, headers})
      :ok
    end

    assert :ok =
             ReturnDispatcher.dispatch(
               "agent-01",
               "ncm-01",
               %{"return_id" => "ncm-1", "operation" => "backup"},
               publisher: publisher
             )

    assert_received {:published, "addons.returns.ncm.v1", _payload, headers}
    assert {"sr-agent-id", "agent-01"} in headers
    assert {"sr-addon-instance", "ncm-01"} in headers
    assert {"nats-expected-stream", "ADDON_RETURNS"} in headers

    assert {:error, :missing_address} =
             ReturnDispatcher.dispatch("", "ncm-01", %{"operation" => "backup"},
               publisher: publisher
             )

    oversized = %{"fsm_json" => String.duplicate("x", 70_000)}

    assert {:error, :payload_too_large} =
             ReturnDispatcher.dispatch("agent-01", "ncm-01", oversized, publisher: publisher)
  end
end
