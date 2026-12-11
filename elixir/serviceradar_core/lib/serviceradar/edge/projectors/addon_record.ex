defmodule ServiceRadar.Edge.Projectors.AddonRecord do
  @moduledoc """
  Projects `serviceradar.addon.record` v1 records: the records a native add-on relays through
  `record-relay:v1`. Each carries one `AddonRecordV1` whose opaque payload core never reads.

  A fresh primary delivery is published before the EdgeRecord ledger transaction, waiting for
  its JetStream PubAck, on `addons.records.<addon_id>.v1` in the core-owned `ADDON_RECORDS`
  stream (`ServiceRadar.Edge.AddonRecordsStream`). The message body is the payload, byte for
  byte. Its headers name its origin:

    * `Sr-Agent-Id` - the agent, from the record's attested origin, never from the payload
    * `Sr-Addon-Id`, `Sr-Addon-Version`, `Sr-Addon-Instance` - the add-on instance the agent ran
    * `Nats-Msg-Id` - `<addon_id>:<agent_id>:<instance>:<seq>`, so a redelivered record inside
      the stream's duplicate window is stored once
    * `Nats-Expected-Stream` - `ADDON_RECORDS`, so no other stream capturing the subject stores it

  A record whose standing grant is no longer current is refused.
  """

  @behaviour ServiceRadar.Edge.Projector

  alias ServiceRadar.Edge.AddonRecordsStream
  alias ServiceRadar.Edge.Compression
  alias ServiceRadar.Edge.OutputGrants
  alias Serviceradar.Edge.V1.AddonRecordV1
  alias Serviceradar.Edge.V1.EdgeRecordV1
  alias ServiceRadar.Edge.WireDecode
  alias ServiceRadar.NATS.JetStreamPublish

  require Logger

  @max_payload_bytes 262_144
  @token ~r/\A[A-Za-z0-9][A-Za-z0-9_-]*\z/
  @version ~r/\A[0-9A-Za-z][0-9A-Za-z.+_-]*\z/

  @doc """
  Decodes and validates the `AddonRecordV1` of an add-on record edge record: no source
  authorization, `EDGE_RECORD_PAYLOAD_FAMILY_RECORD_BATCH_V1`, a well-formed add-on ID, version
  and instance, `seq > 0`, a payload of 1 byte to 256 KiB, `projected_row_count == 1`, and
  `projected_write_bytes == uncompressed_size`.
  """
  @impl true
  def decode(
        %EdgeRecordV1{
          source_authorization: nil,
          payload_family: :EDGE_RECORD_PAYLOAD_FAMILY_RECORD_BATCH_V1
        } = record
      ) do
    with {:ok, body} <- Compression.inner_payload(record),
         {:ok, %AddonRecordV1{} = addon_record} <- WireDecode.decode_addon_record(body),
         :ok <- check(token?(addon_record.addon_id), :addon_record_addon_id),
         :ok <- check(version?(addon_record.addon_version), :addon_record_addon_version),
         :ok <- check(token?(addon_record.instance), :addon_record_instance),
         :ok <- check((addon_record.seq || 0) > 0, :addon_record_seq),
         :ok <- check(payload?(addon_record.payload), :addon_record_payload),
         :ok <- check(record.projected_row_count == 1, :addon_record_row_count),
         :ok <-
           check(
             record.projected_write_bytes == record.uncompressed_size,
             :addon_record_write_bytes
           ) do
      {:ok, addon_record}
    end
  end

  def decode(%EdgeRecordV1{source_authorization: nil}), do: {:error, :unsupported_payload_family}
  def decode(%EdgeRecordV1{}), do: {:error, :addon_record_source_authorization}

  @doc """
  Re-checks the standing output grant, then publishes the payload of a fresh primary delivery
  and waits for its PubAck. A duplicate PubAck counts as published; a PubAck from any stream
  other than `ADDON_RECORDS` does not.

  A record whose grant is revoked before core publishes it is refused and not published; a
  revocation that lands while a publish is in flight can leave that one record on the stream
  while core reports it refused and does not commit it.
  """
  @impl true
  def publish(%EdgeRecordV1{} = record, %AddonRecordV1{} = addon_record, opts) do
    context = record.producer_context
    agent_id = context.origin_principal_id

    with :ok <-
           OutputGrants.check_current(
             Ecto.UUID.load!(context.producer_assignment_id),
             agent_id,
             record.output_contract.contract_id,
             Ecto.UUID.load!(record.network_scope_id),
             context.authority_epoch
           ),
         {:ok, ack} <-
           JetStreamPublish.publish_acked(
             AddonRecordsStream.subject(addon_record.addon_id),
             addon_record.payload,
             [msg_id: msg_id(addon_record, agent_id), headers: headers(addon_record, agent_id)] ++
               Keyword.take(opts, [:request])
           ),
         :ok <- stored_in_addon_records(ack) do
      :ok
    else
      {:error, :output_grant_not_current = reason} ->
        {:refused, reason}

      {:error, reason} ->
        Logger.warning("AddonRecord projector: failed to publish add-on record",
          addon_id: addon_record.addon_id,
          agent_id: agent_id,
          reason: inspect(reason)
        )

        {:error, {:addon_record_publish_failed, reason}}
    end
  end

  @doc "Verifies inside the ledger transaction that a primary delivery's grant is still current."
  @impl true
  def project(_repo, %EdgeRecordV1{} = record, %AddonRecordV1{}, %{primary?: true}) do
    context = record.producer_context

    OutputGrants.check_current(
      Ecto.UUID.load!(context.producer_assignment_id),
      context.origin_principal_id,
      record.output_contract.contract_id,
      Ecto.UUID.load!(record.network_scope_id),
      context.authority_epoch
    )
  end

  def project(_repo, _record, _addon_record, _context), do: :ok

  defp msg_id(%AddonRecordV1{} = addon_record, agent_id) do
    Enum.join(
      [
        addon_record.addon_id,
        agent_id,
        addon_record.instance,
        Integer.to_string(addon_record.seq)
      ],
      ":"
    )
  end

  defp stored_in_addon_records(%{stream: stream}) do
    if stream == AddonRecordsStream.stream_name(),
      do: :ok,
      else: {:error, {:unexpected_stream, stream}}
  end

  defp headers(%AddonRecordV1{} = addon_record, agent_id) do
    [
      {"Nats-Expected-Stream", AddonRecordsStream.stream_name()},
      {"Sr-Agent-Id", agent_id},
      {"Sr-Addon-Id", addon_record.addon_id},
      {"Sr-Addon-Version", addon_record.addon_version},
      {"Sr-Addon-Instance", addon_record.instance}
    ]
  end

  defp token?(value), do: is_binary(value) and Regex.match?(@token, value)
  defp version?(value), do: is_binary(value) and Regex.match?(@version, value)

  defp payload?(payload), do: is_binary(payload) and byte_size(payload) in 1..@max_payload_bytes

  defp check(true, _reason), do: :ok
  defp check(false, reason), do: {:error, reason}
end
