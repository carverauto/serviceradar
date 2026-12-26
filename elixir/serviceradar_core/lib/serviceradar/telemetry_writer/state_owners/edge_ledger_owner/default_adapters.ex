defmodule ServiceRadar.TelemetryWriter.StateOwners.EdgeLedgerOwner.DefaultAdapters do
  @moduledoc """
  Production projector dispatch and dead-letter publishing for `EdgeLedgerOwner`.

  Dispatches state-bearing contracts directly to their catalogued
  `ServiceRadar.Edge.Projector` module (never calling EventWriter
  `.process_batch/1`), and publishes DLQ-eligible refusals to
  `telemetry.edge-record-dlq.v1.*` via `ServiceRadar.NATS.JetStreamPublish`.
  """

  alias ServiceRadar.Edge.ContractCatalog
  alias ServiceRadar.Edge.StreamRoute
  alias Serviceradar.Edge.V1.EdgeOutputContractRef
  alias Serviceradar.Edge.V1.EdgeRecordV1
  alias ServiceRadar.Edge.WireDecode
  alias ServiceRadar.NATS.JetStreamPublish

  @dlq_default_class "bulk"
  @dlq_default_partition "p00"

  @doc """
  Dispatches a state-bearing ledger entry to its `ContractCatalog` projector.
  """
  @spec project(map(), :inserted, module()) ::
          :ok | {:settled, term()} | {:refused, term()} | {:error, term()}
  def project(entry, :inserted, repo \\ ServiceRadar.Repo) when is_map(entry) do
    contract = entry.contract

    version =
      parse_contract_version(entry[:decoded_contract_type] || Map.get(entry.raw, :contract))

    with {:ok, projector} <- lookup_projector(contract, version),
         {:ok, record} <- build_record(entry, contract, version),
         {:ok, decoded} <- decode_for_projector(projector, record) do
      context = build_context(entry)
      run_projector(projector, repo, record, decoded, context)
    else
      {:error, :unknown_contract} -> {:refused, {:unknown_contract, contract}}
      {:error, :missing_record_bytes} -> {:refused, {:missing_record_bytes, contract}}
      {:error, reason} -> {:refused, {:projector_decode_failed, reason}}
    end
  rescue
    error -> {:error, {:projector_exception, Exception.message(error)}}
  end

  @doc """
  Publishes a DLQ envelope to `telemetry.edge-record-dlq.v1.*`, waiting for
  JetStream PubAck.
  """
  @spec publish_dlq(map(), keyword()) :: :ok | {:error, term()}
  def publish_dlq(envelope, opts \\ []) when is_map(envelope) do
    subject = dlq_subject(envelope)
    body = encode_dlq_payload(Map.get(envelope, :payload))
    msg_id = dlq_msg_id(envelope)

    publish_opts =
      [
        headers: List.wrap(Map.get(envelope, :headers)),
        timeout: Keyword.get(opts, :timeout, 5_000)
      ]
      |> maybe_put_msg_id(msg_id)
      |> maybe_put_request(Keyword.get(opts, :request))

    JetStreamPublish.publish(subject, body, publish_opts)
  end

  @doc "Derives the `telemetry.edge-record-dlq.v1.*` subject for `envelope`."
  @spec dlq_subject(map()) :: String.t()
  def dlq_subject(envelope) do
    contract = Map.get(envelope, :contract) || "unknown"
    version = 1
    source_subject = header_value(envelope, "Sr-Edge-Dlq-Source-Subject")

    case source_subject && StreamRoute.dead_letter_route(source_subject, {contract, version}) do
      {:ok, route} ->
        route

      _ ->
        safe_contract = sanitize_token(contract)

        "telemetry.edge-record-dlq.v1.#{@dlq_default_class}.#{@dlq_default_partition}.#{safe_contract}.v#{version}"
    end
  end

  defp lookup_projector(contract, version) do
    case ContractCatalog.projector({contract, version}) do
      {:ok, projector} -> {:ok, projector}
      :error -> {:error, :unknown_contract}
    end
  end

  defp build_record(entry, contract, version) do
    case entry[:decoded_payload] do
      bytes when is_binary(bytes) and bytes != "" ->
        case WireDecode.decode_record(bytes) do
          {:ok, %EdgeRecordV1{} = record} ->
            {:ok, record}

          {:error, _} ->
            {:ok,
             %EdgeRecordV1{
               event_id: Ecto.UUID.dump!(entry.event_id),
               network_scope_id: Ecto.UUID.dump!(entry.scope),
               semantic_envelope_sha256: entry.digest,
               output_contract: %EdgeOutputContractRef{
                 contract_id: contract,
                 contract_version: version
               },
               payload: bytes
             }}
        end

      _ ->
        {:error, :missing_record_bytes}
    end
  end

  defp decode_for_projector(projector, record) do
    if Code.ensure_loaded?(projector) and function_exported?(projector, :decode, 1) do
      apply(projector, :decode, [record])
    else
      {:ok, record}
    end
  end

  defp run_projector(projector, repo, record, decoded, context) do
    _ = Code.ensure_loaded?(projector)

    with :ok <- maybe_publish(projector, repo, record, decoded, context) do
      result = maybe_project(projector, repo, record, decoded, context)

      case result do
        :ok ->
          maybe_committed(projector, record, decoded, context)
          :ok

        {:settled, _} = settled ->
          settled

        {:defer, _} = deferred ->
          {:error, deferred}

        {:refused, _} = refused ->
          refused

        {:error, _} = error ->
          error

        other ->
          {:error, {:unexpected_projector_result, other}}
      end
    end
  end

  defp maybe_publish(projector, repo, record, decoded, context) do
    if function_exported?(projector, :publish, 3) do
      case apply(projector, :publish, [
             record,
             decoded,
             [repo: repo, gateway_id: context.gateway_id]
           ]) do
        :ok -> :ok
        {:ok, _} -> :ok
        other -> other
      end
    else
      :ok
    end
  end

  defp maybe_project(projector, repo, record, decoded, context) do
    if function_exported?(projector, :project, 4) do
      case apply(projector, :project, [repo, record, decoded, context]) do
        {:ok, _} -> :ok
        other -> other
      end
    else
      :ok
    end
  end

  defp maybe_committed(projector, record, decoded, context) do
    if function_exported?(projector, :committed, 3) do
      _ = apply(projector, :committed, [record, decoded, context])
    end

    :ok
  end

  defp build_context(entry) do
    %{
      ledger: :inserted,
      primary?: true,
      audit?: false,
      agent_id: entry.agent_id,
      gateway_id: header_value(entry, "Sr-Gateway-Id"),
      headers: entry.headers
    }
  end

  defp parse_contract_version(raw) when is_binary(raw) do
    case String.split(raw, "/", parts: 2) do
      [_id, "v" <> num] -> parse_pos_int(num)
      [_id, num] -> parse_pos_int(num)
      _ -> 1
    end
  end

  defp parse_contract_version({_id, version}) when is_integer(version) and version > 0,
    do: version

  defp parse_contract_version(_), do: 1

  defp parse_pos_int(str) do
    case Integer.parse(String.trim(str)) do
      {n, ""} when n > 0 -> n
      _ -> 1
    end
  end

  defp encode_dlq_payload(payload) when is_binary(payload), do: payload
  defp encode_dlq_payload(nil), do: <<>>
  defp encode_dlq_payload(payload), do: Jason.encode!(payload)

  defp dlq_msg_id(envelope) do
    case Map.get(envelope, :event_id) do
      id when is_binary(id) and id != "" -> "edge-dlq:#{id}"
      _ -> nil
    end
  end

  defp header_value(envelope, target) do
    envelope
    |> Map.get(:headers, [])
    |> Enum.find_value(fn
      {key, value} when key == target -> value
      _ -> nil
    end)
  end

  defp sanitize_token(token) do
    token
    |> to_string()
    |> String.replace(~r/[^a-zA-Z0-9._-]/, "_")
  end

  defp maybe_put_msg_id(opts, nil), do: opts
  defp maybe_put_msg_id(opts, id), do: Keyword.put(opts, :msg_id, id)

  defp maybe_put_request(opts, fun) when is_function(fun, 3), do: Keyword.put(opts, :request, fun)
  defp maybe_put_request(opts, _), do: opts
end
