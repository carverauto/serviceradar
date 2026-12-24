defmodule ServiceRadar.EventWriter.Processors.EdgeRecordAddonRecordDbTest do
  @moduledoc """
  Database-backed coverage for the add-on record edge-record projector
  (`serviceradar.addon.record` v1): what core publishes on `addons.records.<addon_id>.v1`, and
  that a record is never committed to the ledger without its publish being acknowledged.

  The publish contract is design D3 of `add-addon-media-digest-and-record-relay`: the payload
  unmodified, `Sr-Agent-Id`, `Sr-Addon-Id`, `Sr-Addon-Version` and `Sr-Addon-Instance` headers,
  and `Nats-Msg-Id` `<addon_id>:<agent_id>:<instance>:<seq>`.
  """

  use ServiceRadar.DataCase, async: false

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Edge.IssuerKey
  alias ServiceRadar.Edge.OutputGrants
  alias ServiceRadar.Edge.PublicationIdentity
  alias ServiceRadar.Edge.RecordValidate
  alias ServiceRadar.Edge.SemanticDigest
  alias Serviceradar.Edge.V1.AddonRecordV1
  alias Serviceradar.Edge.V1.EdgeOutputContractRef
  alias Serviceradar.Edge.V1.EdgeProducerContext
  alias Serviceradar.Edge.V1.EdgeRecordV1
  alias ServiceRadar.EventWriter.EdgeRecordTransientError
  alias ServiceRadar.EventWriter.Processors.EdgeRecord
  alias ServiceRadar.Infrastructure.Agent
  alias ServiceRadar.Infrastructure.Partition
  alias ServiceRadar.Inventory.Device
  alias ServiceRadar.Repo
  alias ServiceRadar.SweepJobs.ExecutionSlots

  @contract "serviceradar.addon.record"

  setup_all do
    ServiceRadar.TestSupport.start_core!()
    :ok
  end

  setup do
    actor = SystemActor.system(:edge_record_addon_record_db_test)
    suffix = System.unique_integer([:positive])
    agent_id = "agent-addon-record-#{suffix}"
    partition = partition!(actor)
    register_agent!(agent_id, partition, actor)

    addon_record = %AddonRecordV1{
      addon_id: "ref-addon-#{suffix}",
      addon_version: "1.4.0",
      instance:
        "0190f3b2-7c1e-7a5d-9b3e-#{String.pad_leading(Integer.to_string(suffix), 12, "0")}",
      seq: 42,
      payload: <<0, 255, 10, 0, "opaque">>
    }

    %{agent_id: agent_id, partition: partition, addon_record: addon_record}
  end

  test "a fresh record is published once, byte for byte, with its origin headers", ctx do
    frame = standing_grant_frame(ctx.agent_id, ctx.partition, ctx.addon_record)
    record = ctx.addon_record

    assert {:ok, :inserted} =
             EdgeRecord.ingest(frame.record_bytes, frame.headers, Repo, request: stored_ack())

    subject = "addons.records.#{record.addon_id}.v1"
    payload = record.payload
    assert_received {:published, ^subject, ^payload, request_opts}

    assert Enum.sort(request_opts[:headers]) ==
             Enum.sort([
               {"Nats-Msg-Id", "#{record.addon_id}:#{ctx.agent_id}:#{record.instance}:42"},
               {"Nats-Expected-Stream", "ADDON_RECORDS"},
               {"Sr-Agent-Id", ctx.agent_id},
               {"Sr-Addon-Id", record.addon_id},
               {"Sr-Addon-Version", "1.4.0"},
               {"Sr-Addon-Instance", record.instance}
             ])

    # A redelivery of a record the ledger already holds is not published again.
    assert {:ok, :replay} =
             EdgeRecord.ingest(frame.record_bytes, frame.headers, Repo, request: stored_ack())

    refute_received {:published, _subject, _payload, _opts}
    assert ledger_count(frame.record) == 1
  end

  test "a record whose publish is not acknowledged stays out of the ledger for redelivery", ctx do
    frame = standing_grant_frame(ctx.agent_id, ctx.partition, ctx.addon_record)
    test = self()

    unanswered = fn subject, _body, _opts ->
      send(test, {:attempted, subject})
      {:error, :timeout}
    end

    assert_raise EdgeRecordTransientError, ~r/addon_record_publish_failed/, fn ->
      EdgeRecord.ingest(frame.record_bytes, frame.headers, Repo, request: unanswered)
    end

    assert_received {:attempted, _subject}
    assert ledger_count(frame.record) == 0

    assert {:ok, :inserted} =
             EdgeRecord.ingest(frame.record_bytes, frame.headers, Repo, request: stored_ack())

    assert ledger_count(frame.record) == 1
  end

  test "a record acknowledged by another stream stays out of the ledger for redelivery", ctx do
    frame = standing_grant_frame(ctx.agent_id, ctx.partition, ctx.addon_record)

    assert_raise RuntimeError, ~r/unexpected_stream/, fn ->
      EdgeRecord.ingest(frame.record_bytes, frame.headers, Repo, request: stored_ack("OTHER"))
    end

    assert ledger_count(frame.record) == 0
  end

  test "a record is refused, and nothing published, once its standing grant is revoked", ctx do
    frame = standing_grant_frame(ctx.agent_id, ctx.partition, ctx.addon_record)
    assert {:ok, 1} = OutputGrants.revoke_agent(ctx.agent_id, :identity_superseded)

    assert {:error, :output_grant_not_current} =
             EdgeRecord.ingest(frame.record_bytes, frame.headers, Repo, request: stored_ack())

    refute_received {:published, _subject, _payload, _opts}
    assert ledger_count(frame.record) == 0
  end

  defp stored_ack(stream \\ "ADDON_RECORDS") do
    test = self()

    fn subject, body, request_opts ->
      send(test, {:published, subject, body, request_opts})
      {:ok, %{body: Jason.encode!(%{"stream" => stream, "seq" => 1})}}
    end
  end

  defp standing_grant_frame(agent_id, partition, %AddonRecordV1{} = addon_record) do
    {:ok, grant} = OutputGrants.reconcile(agent_id, @contract, partition.id)
    payload = AddonRecordV1.encode(addon_record)
    now = DateTime.utc_now()

    contract = %{
      contract_id: @contract,
      contract_version: 1,
      contract_bundle_sha256: :crypto.hash(:sha256, "addon-record-bundle"),
      registry_epoch: 1,
      registry_snapshot_sha256: :crypto.hash(:sha256, "registry"),
      cost_model_version: 1,
      max_projected_row_count: 1,
      max_projected_write_bytes: 524_288
    }

    key = IssuerKey.from_seed(:binary.copy(<<0x5C>>, 32))
    production = OutputGrants.production_capability(grant, contract, key, now)
    {:production, claims} = production.claims

    record = %EdgeRecordV1{
      event_id: Ecto.UUID.dump!(ExecutionSlots.mint_id(now)),
      output_contract:
        struct(
          EdgeOutputContractRef,
          Map.take(claims, [
            :contract_id,
            :contract_version,
            :contract_bundle_sha256,
            :registry_epoch,
            :registry_snapshot_sha256,
            :effective_grant_sha256
          ])
        ),
      production_capability: production,
      payload_family: :EDGE_RECORD_PAYLOAD_FAMILY_RECORD_BATCH_V1,
      compression: :EDGE_RECORD_COMPRESSION_NONE,
      encoded_size: byte_size(payload),
      uncompressed_size: byte_size(payload),
      payload_sha256: :crypto.hash(:sha256, payload),
      producer_context: %EdgeProducerContext{
        origin_kind: :EDGE_ORIGIN_KIND_AGENT,
        origin_principal_id: agent_id,
        producer_instance_id: agent_id,
        producer_assignment_id: claims.producer_assignment_id,
        authority_epoch: claims.authority_epoch,
        run_id: claims.run_id,
        run_shard: 0,
        scope_id: claims.scope_id,
        scope_sha256: claims.scope_sha256,
        package_id: claims.package_id,
        package_sha256: claims.package_sha256
      },
      route_profile: :EDGE_RECORD_ROUTE_PROFILE_DURABLE_RECORDS_V1,
      traffic_class: :EDGE_RECORD_TRAFFIC_CLASS_BULK,
      network_scope_id: Ecto.UUID.dump!(partition.id),
      projected_row_count: 1,
      projected_write_bytes: byte_size(payload),
      cost_model_version: 1,
      payload: payload
    }

    record = %{record | semantic_envelope_sha256: SemanticDigest.compute(record)}
    record_bytes = EdgeRecordV1.encode(record)
    assert {:ok, _} = RecordValidate.validate_bytes(record_bytes)
    record_sha256 = :crypto.hash(:sha256, record_bytes)

    slot = %{
      network_scope_id: record.network_scope_id,
      authenticated_agent_id: agent_id,
      spool_id: random_uuid(7),
      sequence: 1
    }

    {:ok, nats_msg_id} =
      PublicationIdentity.nats_msg_id(slot, record.semantic_envelope_sha256, record_sha256)

    {:ok, delivery_id} = PublicationIdentity.delivery_id(slot)

    {:ok, provenance} =
      PublicationIdentity.transport_provenance(%{
        edge: slot,
        delivery_mode: PublicationIdentity.mode_fresh(),
        delivery_proof: nil,
        record_sha256: record_sha256,
        route_map_version: 1
      })

    headers = %{
      "Nats-Msg-Id" => nats_msg_id,
      "Sr-Edge-Delivery-Id" => delivery_id,
      "Sr-Edge-Transport-Provenance" => provenance
    }

    %{record: record, record_bytes: record_bytes, headers: headers}
  end

  defp partition!(actor) do
    slug = "edge-addon-record-#{System.unique_integer([:positive])}"

    Partition
    |> Ash.Changeset.for_create(:create, %{name: slug, slug: slug}, actor: actor)
    |> Ash.create!()
  end

  defp register_agent!(agent_id, partition, actor) do
    device =
      Device
      |> Ash.Changeset.for_create(
        :create,
        %{
          uid: "device-#{agent_id}",
          ip: "198.51.100.77",
          partition: partition.slug,
          hostname: agent_id
        },
        actor: actor
      )
      |> Ash.create!()

    Agent
    |> Ash.Changeset.for_create(
      :register,
      %{uid: agent_id, device_uid: device.uid, capabilities: []},
      actor: actor
    )
    |> Ash.create!()
  end

  defp ledger_count(record) do
    %{rows: [[count]]} =
      Repo.query!(
        "SELECT count(*) FROM platform.event_ledger WHERE network_scope_id = $1::uuid AND event_id = $2::uuid",
        [record.network_scope_id, record.event_id]
      )

    count
  end

  defp random_uuid(version) do
    <<b0::binary-6, v::8, b1::8, var::8, b2::binary-7>> = :crypto.strong_rand_bytes(16)
    new_v = Bitwise.bor(Bitwise.bsl(version, 4), Bitwise.band(v, 0x0F))
    new_var = Bitwise.bor(0x80, Bitwise.band(var, 0x3F))
    <<b0::binary, new_v::8, b1::8, new_var::8, b2::binary>>
  end
end
