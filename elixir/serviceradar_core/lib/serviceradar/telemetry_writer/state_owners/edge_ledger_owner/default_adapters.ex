defmodule ServiceRadar.TelemetryWriter.StateOwners.EdgeLedgerOwner.DefaultAdapters do
  @moduledoc """
  Production projector dispatch and dead-letter publishing for `EdgeLedgerOwner`.

  Dispatches state-bearing contracts directly to their catalogued
  `ServiceRadar.Edge.Projector` module (never calling EventWriter
  `.process_batch/1`), and publishes DLQ-eligible refusals to
  `telemetry.edge-record-dlq.v1.*` via `ServiceRadar.NATS.JetStreamPublish`.
  """

  alias ServiceRadar.Edge.ContractCatalog
  alias ServiceRadar.Edge.ResolvedRoute
  alias ServiceRadar.Edge.StreamRoute
  alias Serviceradar.Edge.V1.EdgeRecordV1
  alias ServiceRadar.Edge.WireDecode
  alias ServiceRadar.NATS.JetStreamPublish
  alias ServiceRadar.TelemetryWriter.StateOwners.IdempotencyCache

  @dlq_default_class "bulk"
  @dlq_default_partition "p00"

  @doc """
  Dispatches a state-bearing ledger entry to its `ContractCatalog` projector.
  """
  @spec project(map(), :inserted | :replay, module()) ::
          {:after_commit, (-> term())}
          | {:defer, atom()}
          | :ok
          | {:settled, term()}
          | {:refused, term()}
          | {:error, term()}
  def project(entry, outcome, repo \\ ServiceRadar.Repo) when is_map(entry) do
    contract = entry.contract

    with {:ok, record} <- build_record(entry),
         %{contract_id: ^contract, contract_version: version} <- record.output_contract,
         {:ok, projector} <- lookup_projector(contract, version),
         {:ok, decoded} <- decode_for_projector(projector, record) do
      decoded =
        if contract == "serviceradar.telemetry.batch" do
          {batch, _body, producer} = decoded

          records =
            Enum.filter(
              batch.records,
              &(&1.payload_kind in [
                  :TELEMETRY_PAYLOAD_KIND_DISCOVERY_V1,
                  :TELEMETRY_PAYLOAD_KIND_EXTERNAL_TOPOLOGY_V1
                ])
            )

          batch = %{batch | records: records}
          {batch, batch.__struct__.encode(batch), producer}
        else
          decoded
        end

      context = build_context(entry, outcome)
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
    {subject, expected_stream} = dlq_route(envelope)
    body = encode_dlq_payload(Map.get(envelope, :payload))
    msg_id = dlq_msg_id(envelope)

    publish_opts =
      [
        headers: [
          {"Nats-Expected-Stream", expected_stream}
          | List.wrap(Map.get(envelope, :headers))
        ],
        timeout: Keyword.get(opts, :timeout, 5_000)
      ]
      |> maybe_put_msg_id(msg_id)
      |> maybe_put_request(Keyword.get(opts, :request))

    JetStreamPublish.publish(subject, body, publish_opts)
  end

  @doc "Derives the `telemetry.edge-record-dlq.v1.*` subject for `envelope`."
  @spec dlq_subject(map()) :: String.t()
  def dlq_subject(envelope), do: envelope |> dlq_route() |> elem(0)

  defp dlq_route(envelope) do
    contract = Map.get(envelope, :contract) || "unknown"

    version =
      case build_record(%{decoded_payload: envelope[:payload]}) do
        {:ok, %{output_contract: %{contract_version: v}}} -> v
        _ -> 1
      end

    source_subject = header_value(envelope, "Sr-Edge-Dlq-Source-Subject")

    case source_subject && StreamRoute.dead_letter_route(source_subject, {contract, version}) do
      {:ok, %ResolvedRoute{subject: subject, expected_stream: expected_stream}} ->
        {subject, expected_stream}

      _ ->
        safe_contract = sanitize_token(contract)

        subject =
          "telemetry.edge-record-dlq.v1.#{@dlq_default_class}.#{@dlq_default_partition}.#{safe_contract}.v#{version}"

        {subject, fallback_expected_stream(subject)}
    end
  end

  defp fallback_expected_stream(subject) do
    "TELEMETRY_EDGE_RECORD_DLQ_V1_" <>
      (subject |> String.split(".") |> Enum.at(3) |> String.upcase())
  end

  defp lookup_projector(contract, version) do
    case ContractCatalog.projector({contract, version}) do
      {:ok, projector} -> {:ok, projector}
      :error -> {:error, :unknown_contract}
    end
  end

  defp build_record(entry) do
    case entry[:decoded_payload] do
      bytes when is_binary(bytes) and bytes != "" ->
        case WireDecode.decode_record(bytes) do
          {:ok, %EdgeRecordV1{} = record} ->
            {:ok, record}

          {:error, _} = error ->
            error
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

  def run_projector(projector, repo, record, decoded, context) do
    _ = Code.ensure_loaded?(projector)
    publish? = function_exported?(projector, :publish, 3)
    committed? = function_exported?(projector, :committed, 3)

    result =
      if publish? and not context.primary? do
        :ok
      else
        maybe_project(projector, repo, record, decoded, context)
      end

    case result do
      success when success == :ok or (is_tuple(success) and elem(success, 0) == :settled) ->
        if publish? or (context.primary? and committed?) do
          {:after_commit, fn -> publish_and_commit(projector, repo, record, decoded, context) end}
        else
          success
        end

      {:defer, state} = deferred when state in [:pending, :blocked] ->
        deferred

      {:refused, _} = refused ->
        refused

      {:error, _} = error ->
        normalize_projector_result(error)

      other ->
        {:error, {:unexpected_projector_result, other}}
    end
  end

  defp publish_and_commit(projector, repo, record, decoded, context) do
    key = record.network_scope_id <> record.event_id

    if context.primary? or not IdempotencyCache.seen?(:edge_projection, key) do
      case maybe_publish(projector, repo, record, decoded, context) do
        result when result == :ok or (is_tuple(result) and elem(result, 0) == :settled) ->
          if function_exported?(projector, :committed, 3) do
            projector.committed(record, decoded, %{context | primary?: true})
          end

          IdempotencyCache.record(:edge_projection, key)

        {:refused, _} = refused ->
          refused

        {:error, _} = error ->
          normalize_projector_result(error)

        other ->
          {:error, {:unexpected_projector_result, other}}
      end
    end
  end

  def complete(summary) do
    Enum.reduce(Enum.reverse(summary.callbacks), summary, fn {raw, callback}, acc ->
      case normalize_projector_result(invoke(callback)) do
        {:refused, reason} -> %{acc | refused: [{raw, reason} | acc.refused]}
        {:error, reason} -> %{acc | deferred: [{raw, reason} | acc.deferred]}
        _ -> acc
      end
    end)
  end

  defp normalize_projector_result({:error, {:source_snapshot_activation_failed, _} = reason}),
    do: {:refused, reason}

  defp normalize_projector_result(result), do: result

  defp invoke(callback) do
    callback.()
  rescue
    error -> {:error, {:projector_exception, Exception.message(error)}}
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

  defp build_context(entry, outcome) do
    %{
      ledger: outcome,
      primary?: outcome == :inserted,
      audit?: false,
      agent_id: entry.agent_id,
      gateway_id: header_value(entry, "Sr-Gateway-Id"),
      headers: entry.headers
    }
  end

  defp encode_dlq_payload(payload) when is_binary(payload), do: payload
  defp encode_dlq_payload(nil), do: <<>>
  defp encode_dlq_payload(payload), do: Jason.encode!(payload)

  defp dlq_msg_id(envelope) do
    case {header_value(envelope, "Sr-Edge-Dlq-Source-Stream"),
          header_value(envelope, "Sr-Edge-Dlq-Source-Sequence")} do
      {stream, seq} when is_binary(stream) and is_binary(seq) -> "edge-dlq:#{stream}:#{seq}"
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
