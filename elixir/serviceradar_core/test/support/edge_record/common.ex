defmodule ServiceRadar.TestSupport.EdgeRecord.Common do
  @moduledoc false

  import ExUnit.Assertions
  import ExUnit.CaptureLog

  alias ServiceRadar.Edge.IssuerKey
  alias ServiceRadar.Edge.LateAdmission
  alias ServiceRadar.Edge.ProjectionRows
  alias ServiceRadar.Edge.PublicationIdentity
  alias ServiceRadar.Edge.RecordValidate
  alias ServiceRadar.Edge.SemanticDigest
  alias Serviceradar.Edge.V1.EdgeRecordV1
  alias Serviceradar.Edge.V1.SweepObservationBatchV1
  alias ServiceRadar.Infrastructure.Agent
  alias ServiceRadar.Infrastructure.Partition
  alias ServiceRadar.Inventory.Device
  alias Serviceradar.Metric.V1.MetricBatch
  alias ServiceRadar.Repo
  alias ServiceRadar.SweepJobs.ExecutionSlots

  # Registers a gateway and connects the agent to it, as the legacy status names it.
  def attach_gateway!(agent_id, actor) do
    gateway_id = "gateway-#{System.unique_integer([:positive])}"

    ServiceRadar.Infrastructure.Gateway
    |> Ash.Changeset.for_create(:register, %{id: gateway_id}, actor: actor)
    |> Ash.create!(domain: ServiceRadar.Infrastructure)

    Repo.query!("UPDATE platform.ocsf_agents SET gateway_id = $1 WHERE uid = $2", [
      gateway_id,
      agent_id
    ])

    gateway_id
  end

  def fixture_targets(nil), do: ["192.0.2.10", "192.0.2.11"]

  def fixture_targets(batch),
    do: Enum.map(batch.hosts, fn %{address: <<a, b, c, d>>} -> "#{a}.#{b}.#{c}.#{d}" end)

  # A fixture batch names its sweep group, so the group is created under that id.
  def fixture_group_id(changeset, nil), do: changeset

  def fixture_group_id(changeset, batch),
    do:
      Ash.Changeset.force_change_attribute(changeset, :id, Ecto.UUID.load!(batch.sweep_group_id))

  # Re-encodes a metrics frame with another ingest identity source, keeping its slot.
  def with_source(frame, source) do
    batch = %{frame.batch | ingest_identity: %{frame.batch.ingest_identity | source: source}}
    payload = MetricBatch.encode(batch)

    record = %{
      frame.record
      | payload: payload,
        encoded_size: byte_size(payload),
        uncompressed_size: byte_size(payload),
        payload_sha256: :crypto.hash(:sha256, payload)
    }

    record
    |> encode_frame(batch, frame.slot)
    |> Map.merge(Map.take(frame, [:agent_id, :partition_id]))
  end

  def stored_ack(tag \\ :metrics_published, stream \\ "metrics") do
    test = self()

    fn subject, body, request_opts ->
      send(test, {tag, subject, body, request_opts})
      {:ok, %{body: ~s({"stream":"#{stream}","seq":1})}}
    end
  end

  def next_frame(frame, batch) do
    payload = SweepObservationBatchV1.encode(batch)

    event_id =
      Ecto.UUID.dump!(
        ExecutionSlots.mint_id(DateTime.from_unix!(batch.observed_at_unix_nano, :nanosecond))
      )

    record = %{
      frame.record
      | event_id: event_id,
        payload: payload,
        encoded_size: byte_size(payload),
        uncompressed_size: byte_size(payload),
        payload_sha256: :crypto.hash(:sha256, payload),
        projected_row_count: length(ProjectionRows.sweep(batch))
    }

    encode_frame(record, batch, %{frame.slot | sequence: frame.slot.sequence + 1})
  end

  def encode_frame(record, batch, slot, opts \\ []) do
    write_bytes =
      if (record.projected_write_bytes || 0) > 0,
        do: record.projected_write_bytes,
        else: record.projected_row_count * 2_048

    record = %{record | projected_write_bytes: write_bytes}
    record = %{record | semantic_envelope_sha256: SemanticDigest.compute(record)}
    record_bytes = EdgeRecordV1.encode(record)
    assert {:ok, _} = RecordValidate.validate_bytes(record_bytes)
    record_sha256 = :crypto.hash(:sha256, record_bytes)

    {:ok, nats_msg_id} =
      PublicationIdentity.nats_msg_id(slot, record.semantic_envelope_sha256, record_sha256)

    {:ok, delivery_id} = PublicationIdentity.delivery_id(slot)

    delivery_mode = Keyword.get(opts, :delivery_mode, PublicationIdentity.mode_fresh())
    late_grant = late_admission_grant(record, slot, record_sha256, Keyword.get(opts, :late_grant))

    delivery_proof =
      cond do
        delivery_mode == PublicationIdentity.mode_fresh() ->
          nil

        late_grant != nil ->
          {:ok, proof} = PublicationIdentity.delivery_proof_digest(late_grant, delivery_mode)
          proof

        true ->
          :crypto.hash(:sha256, "delivery-proof")
      end

    {:ok, provenance} =
      PublicationIdentity.transport_provenance(%{
        edge: slot,
        delivery_mode: delivery_mode,
        delivery_proof: delivery_proof,
        record_sha256: record_sha256,
        route_map_version: 1
      })

    headers = %{
      "Nats-Msg-Id" => nats_msg_id,
      "Sr-Edge-Delivery-Id" => delivery_id,
      "Sr-Edge-Transport-Provenance" => provenance
    }

    headers =
      case Keyword.get(opts, :gateway_header) do
        id when is_binary(id) and id != "" -> Map.put(headers, "Sr-Edge-Gateway-Id", id)
        _ -> headers
      end

    headers =
      if late_grant,
        do:
          Map.put(
            headers,
            "Sr-Edge-Late-Admission-Grant",
            PublicationIdentity.encode_late_admission_grant(late_grant)
          ),
        else: headers

    %{
      record_bytes: record_bytes,
      headers: headers,
      record: record,
      batch: batch,
      slot: slot,
      late_grant: late_grant
    }
  end

  # Core's late-admission grant for this exact record and slot, deciding `{publication, reason}`,
  # signed with the issuer key EventWriter verifies against.
  defp late_admission_grant(_record, _slot, _record_sha256, nil), do: nil

  defp late_admission_grant(record, slot, record_sha256, {publication, reason}) do
    {:ok, key} = IssuerKey.configured()

    LateAdmission.grant(
      %{
        event_id: record.event_id,
        record_sha256: record_sha256,
        spool_id: slot.spool_id,
        sequence: slot.sequence,
        authority_epoch: record.producer_context.authority_epoch
      },
      {:grant, publication, reason},
      key,
      DateTime.utc_now()
    )
  end

  def partition!(bytes, actor) do
    case Repo.get(Partition, Ecto.UUID.cast!(bytes)) do
      nil ->
        slug = "edge-#{System.unique_integer([:positive])}"

        Partition
        |> Ash.Changeset.for_create(:create, %{name: slug, slug: slug}, actor: actor)
        |> Ash.create!()

      partition ->
        partition
    end
  end

  def ensure_agent!(agent_id, partition, actor, capabilities \\ []) do
    if !Repo.get(Agent, agent_id) do
      device =
        Device
        |> Ash.Changeset.for_create(
          :create,
          %{
            uid: "device-#{agent_id}",
            ip: "198.51.100.254",
            partition: partition.slug,
            hostname: agent_id
          },
          actor: actor
        )
        |> Ash.create!()

      Agent
      |> Ash.Changeset.for_create(
        :register,
        %{uid: agent_id, device_uid: device.uid, capabilities: capabilities},
        actor: actor
      )
      |> Ash.create!()
    end
  end

  # UUID with a canonical version nibble (byte 6) and RFC-variant bits (byte
  # 8) -- the shape ServiceRadar.Edge.PublicationIdentity's slot validators
  # require, without depending on Ecto.UUID (these are raw 16-byte protobuf
  # `bytes`, not string-form UUIDs).
  def random_uuid(version) do
    <<b0::binary-6, v::8, b1::8, var::8, b2::binary-7>> = :crypto.strong_rand_bytes(16)
    new_v = Bitwise.bor(Bitwise.bsl(version, 4), Bitwise.band(v, 0x0F))
    new_var = Bitwise.bor(0x80, Bitwise.band(var, 0x3F))
    <<b0::binary, new_v::8, b1::8, new_var::8, b2::binary>>
  end

  def with_telemetry(events, callback, fun) do
    handler_id = "edge-record-telemetry-#{System.unique_integer([:positive])}"
    :ok = :telemetry.attach_many(handler_id, events, callback, nil)

    try do
      fun.()
    after
      :telemetry.detach(handler_id)
    end
  end

  # capture_log/1 in an async test also captures every concurrent test's log
  # lines, so keep only the first line of each entry this process logged.
  def capture_own_log(fun) do
    tag = "pid=#{:erlang.pid_to_list(self())} "

    [format: "$metadata[$level] $message\n", metadata: [:pid]]
    |> capture_log(fun)
    |> String.split("\n")
    |> Enum.filter(&String.starts_with?(&1, tag))
    |> Enum.join("\n")
  end
end
