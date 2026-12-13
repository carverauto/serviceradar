defmodule ServiceRadar.Edge.Projectors.AddonRecordTest do
  # The record rules are design D3 of add-addon-media-digest-and-record-relay: a non-zero seq,
  # a payload of 1 byte to 256 KiB, one projected row whose write cost is the record's size,
  # and an add-on identity that is safe as a subject token and a Nats-Msg-Id segment.
  use ExUnit.Case, async: true

  alias ServiceRadar.Edge.ContractBundle
  alias ServiceRadar.Edge.OutputContract
  alias ServiceRadar.Edge.Projectors.AddonRecord
  alias Serviceradar.Edge.V1.AddonRecordV1
  alias Serviceradar.Edge.V1.EdgeRecordV1
  alias Serviceradar.Edge.V1.EdgeSourceAuthorizationV1

  @valid %AddonRecordV1{
    addon_id: "ref-addon",
    addon_version: "1.4.0+build.7",
    instance: "0190f3b2-7c1e-7a5d-9b3e-2f6a8c4d1e0f",
    seq: 9,
    payload: <<0, 255, 10, 0>>
  }

  defp edge_record(%AddonRecordV1{} = addon_record, overrides \\ []) do
    body = AddonRecordV1.encode(addon_record)

    struct(
      %EdgeRecordV1{
        payload_family: :EDGE_RECORD_PAYLOAD_FAMILY_RECORD_BATCH_V1,
        compression: :EDGE_RECORD_COMPRESSION_NONE,
        payload: body,
        encoded_size: byte_size(body),
        uncompressed_size: byte_size(body),
        payload_sha256: :crypto.hash(:sha256, body),
        projected_row_count: 1,
        projected_write_bytes: byte_size(body)
      },
      overrides
    )
  end

  test "a well-formed record decodes to its payload unchanged, up to 256 KiB" do
    largest = %{@valid | payload: :binary.copy(<<7>>, 262_144)}

    assert {:ok, %AddonRecordV1{payload: <<0, 255, 10, 0>>}} =
             AddonRecord.decode(edge_record(@valid))

    assert {:ok, %AddonRecordV1{payload: payload}} = AddonRecord.decode(edge_record(largest))
    assert byte_size(payload) == 262_144
  end

  test "a record outside the contract is refused" do
    cases = [
      {:addon_record_payload, %{@valid | payload: :binary.copy(<<7>>, 262_145)}, []},
      {:addon_record_payload, %{@valid | payload: ""}, []},
      {:addon_record_seq, %{@valid | seq: 0}, []},
      {:addon_record_addon_id, %{@valid | addon_id: "ref.addon"}, []},
      {:addon_record_addon_id, %{@valid | addon_id: "ref:addon"}, []},
      {:addon_record_instance, %{@valid | instance: ""}, []},
      {:addon_record_addon_version, %{@valid | addon_version: "1.4.0 rc"}, []},
      {:addon_record_row_count, @valid, [projected_row_count: 2]},
      {:addon_record_write_bytes, @valid, [projected_write_bytes: 1]},
      {:addon_record_source_authorization, @valid,
       [source_authorization: %EdgeSourceAuthorizationV1{}]}
    ]

    for {reason, addon_record, overrides} <- cases do
      assert {:error, ^reason} = AddonRecord.decode(edge_record(addon_record, overrides)),
             "expected #{reason} for #{inspect(Map.take(addon_record, [:addon_id, :seq]))} #{inspect(overrides)}"
    end
  end

  # The agent holds, and never drops, a record its grant cannot carry, so the issued grant has to
  # carry a full-size payload plus its identity. Identities have no length bound; the grant
  # reserves the edge-record ceiling (design D3), far above any realistic identity.
  test "the standing grant carries a full-size record with a long identity" do
    largest =
      AddonRecordV1.encode(%AddonRecordV1{
        addon_id: String.duplicate("a", 128),
        addon_version: String.duplicate("1", 128),
        instance: String.duplicate("i", 128),
        seq: 0xFFFF_FFFF_FFFF_FFFF,
        payload: :binary.copy(<<0xAB>>, 262_144)
      })

    epoch = %{
      epoch: 1_000_001,
      snapshot_sha256: :binary.copy(<<0xCD>>, 32),
      contracts: ContractBundle.local().contracts
    }

    assert {:ok, contract} = OutputContract.from_epoch(epoch, {"serviceradar.addon.record", 1})
    assert contract.max_projected_row_count == 1
    assert contract.max_projected_write_bytes >= byte_size(largest)
    assert contract.max_projected_write_bytes == 524_288
  end
end
