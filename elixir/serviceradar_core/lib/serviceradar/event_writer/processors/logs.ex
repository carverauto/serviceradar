defmodule ServiceRadar.EventWriter.Processors.Logs do
  @moduledoc """
  Processor for OpenTelemetry log messages.

  Parses OTEL logs from NATS JetStream and stores them using the native OTEL
  schema: in the warehouse `logs` table when logs are routed there
  (`Destination.warehouse?/1`), otherwise in the CNPG `logs` hypertable.
  Never both.

  ## Message Format

  Supports:
  - JSON log records (OTEL-style fields)
  - OTLP protobuf `ExportLogsServiceRequest`, read only on `logs.otel`,
    `logs.otel.*` and `logs.normalized.*`; on any other `logs.` subject a
    protobuf body is refused
  - Collector-normalized OTLP batches on `logs.normalized.<kind>`, which
    require the `Sr-Log-Schema: otlp-normalized-v1` header and are stored
    without running Zen rules again. The collector decides the columns OTLP
    has no field for and sends them as `serviceradar.column.*` record
    attributes, which become the columns and are not stored as attributes
  """

  alias ServiceRadar.Analytics.StarRocks.Destination
  alias ServiceRadar.EventWriter.BulkInsert
  alias ServiceRadar.EventWriter.FieldParser
  alias ServiceRadar.EventWriter.IngestAttribution
  alias ServiceRadar.EventWriter.Processors.LogDecoder
  alias ServiceRadar.EventWriter.ServiceCatalog
  alias ServiceRadar.EventWriter.SignalTelemetry
  alias ServiceRadar.EventWriter.StableId
  alias ServiceRadar.Observability.LogPromotion
  alias ServiceRadar.Observability.LogPubSub

  require Logger

  @common_insert_placeholders %{
    trace_id: :logs_trace_id,
    span_id: :logs_span_id,
    severity_text: :logs_severity_text,
    body: :logs_body,
    event_name: :logs_event_name,
    source: :logs_source,
    source_ip: :logs_source_ip,
    service_name: :logs_service_name,
    service_version: :logs_service_version,
    service_instance: :logs_service_instance,
    scope_name: :logs_scope_name,
    scope_version: :logs_scope_version,
    attributes: :logs_attributes,
    resource_attributes: :logs_resource_attributes,
    scope_attributes: :logs_scope_attributes,
    ingest_identity: :logs_ingest_identity,
    ingest_agent_id: :logs_ingest_agent_id,
    ingest_partition: :logs_ingest_partition
  }
  def table_name, do: "logs"
  def process_batch(messages), do: process_batch(messages, [])

  def process_batch(messages, opts) do
    SignalTelemetry.emit(:logs, :received, length(messages))

    # DB connection's search_path determines the schema
    {rows, rejected} = build_rows(messages)
    SignalTelemetry.emit(:logs, :rejected, rejected)

    if Enum.empty?(rows) do
      {:ok, 0}
    else
      insert_log_rows(rows, opts)
    end
  rescue
    e ->
      Logger.error("Logs batch insert failed: #{inspect(e)}")
      {:error, e}
  end

  def parse_message(%{data: data, metadata: metadata}) do
    attribution = IngestAttribution.from_metadata(metadata)

    data
    |> LogDecoder.decode(metadata)
    |> IngestAttribution.attach(attribution)
    |> FieldParser.replace_row_nul()
    |> stabilize_ids(metadata)
  end

  @doc false
  def prepare_rows_for_insert(rows) when is_list(rows) do
    rows
    |> Enum.map(&encode_text_columns/1)
    |> replace_repeated_values_with_placeholders()
  end

  # Private functions

  defp build_rows(messages) do
    parsed = Enum.map(messages, &parse_message/1)
    rejected = Enum.count(parsed, &is_nil/1)

    rows =
      parsed
      |> Enum.reject(&is_nil/1)
      |> Enum.flat_map(&List.wrap/1)

    {rows, rejected}
  end

  defp insert_log_rows(rows, opts) do
    with {:ok, count} <- store_log_rows(rows),
         :ok <- promotion_result(maybe_promote_logs(rows, opts)) do
      record_services(rows, count)
    end
  end

  # Logs are written to the one store they are read from.
  defp store_log_rows(rows) do
    with {:ok, count} <- Destination.store(:logs, rows, fn -> insert_cnpg(rows) end) do
      SignalTelemetry.emit(:logs, :written, count)
      LogPubSub.broadcast_ingest(%{count: count})
      {:ok, count}
    end
  end

  defp insert_cnpg(rows) do
    {rows_for_insert, placeholders} = prepare_rows_for_insert(rows)

    # DB connection's search_path determines the schema
    {count, _} =
      BulkInsert.insert_all(table_name(), rows_for_insert, insert_options(placeholders))

    count
  end

  defp promotion_result({:error, _reason} = error), do: error
  defp promotion_result(_result), do: :ok

  # After the batch is durable in its store. Best-effort: never fails the batch.
  defp record_services(rows, count) do
    _ = ServiceCatalog.record(:logs, rows)
    {:ok, count}
  end

  # A message that came from JetStream gets row ids derived from its identity
  # and each record's position in it, so a redelivery after a failed batch
  # conflicts with the rows already stored and promotes nothing twice. A
  # message with no JetStream identity keeps its generated ids.
  defp stabilize_ids(nil, _metadata), do: nil

  defp stabilize_ids(parsed, metadata) do
    case StableId.message_identity(metadata) do
      nil ->
        parsed

      identity ->
        stable =
          parsed
          |> List.wrap()
          |> Enum.with_index()
          |> Enum.map(fn {row, index} ->
            Map.put(row, :id, StableId.uuid("log:#{identity}:#{index}"))
          end)

        if is_list(parsed), do: stable, else: hd(stable)
    end
  end

  defp encode_text_columns(row) when is_map(row) do
    row
    |> maybe_stringify_text(:trace_id)
    |> maybe_stringify_text(:span_id)
    |> maybe_stringify_text(:severity_text)
    |> maybe_stringify_text(:body)
    |> maybe_stringify_text(:event_name)
    |> maybe_stringify_text(:source)
    |> maybe_stringify_text(:source_ip)
    |> maybe_stringify_text(:service_name)
    |> maybe_stringify_text(:service_version)
    |> maybe_stringify_text(:service_instance)
    |> maybe_stringify_text(:scope_name)
    |> maybe_stringify_text(:scope_version)
    |> maybe_encode_text(:attributes)
    |> maybe_encode_text(:resource_attributes)
    |> maybe_encode_text(:scope_attributes)
  end

  defp maybe_encode_text(row, key) do
    case Map.get(row, key) do
      value when is_map(value) or is_list(value) ->
        Map.put(row, key, FieldParser.encode_json(value))

      _ ->
        row
    end
  end

  defp maybe_stringify_text(row, key) do
    case Map.get(row, key) do
      nil -> row
      value when is_binary(value) -> row
      value -> Map.put(row, key, to_string(value))
    end
  end

  defp replace_repeated_values_with_placeholders(rows) do
    {prepared_rows, placeholders} =
      Enum.reduce(@common_insert_placeholders, {rows, %{}}, fn {column, placeholder},
                                                               {current_rows,
                                                                current_placeholders} ->
        case repeated_value(current_rows, column) do
          {:ok, value} ->
            rows_with_placeholder =
              Enum.map(current_rows, fn row ->
                if Map.get(row, column) == value do
                  Map.put(row, column, {:placeholder, placeholder})
                else
                  row
                end
              end)

            {rows_with_placeholder, Map.put(current_placeholders, placeholder, value)}

          :skip ->
            {current_rows, current_placeholders}
        end
      end)

    {prepared_rows, placeholders}
  end

  defp repeated_value(rows, column) do
    values =
      Enum.flat_map(rows, fn row ->
        case Map.fetch(row, column) do
          {:ok, nil} -> []
          {:ok, {:placeholder, _}} -> []
          {:ok, value} -> [value]
          :error -> []
        end
      end)

    case Enum.uniq(values) do
      [value] when length(values) > 1 -> {:ok, value}
      _ -> :skip
    end
  end

  defp insert_options(placeholders) when map_size(placeholders) == 0 do
    [on_conflict: :nothing, returning: false]
  end

  defp insert_options(placeholders) do
    [on_conflict: :nothing, returning: false, placeholders: placeholders]
  end

  defp maybe_promote_logs(rows, opts) do
    # DB connection's search_path determines the schema
    promotion_rows = Enum.map(rows, &canonicalize_generated_log_id/1)
    LogPromotion.promote(promotion_rows, opts)
  end

  # Log rows use raw UUID bytes for PostgreSQL inserts. Promotion metadata is
  # JSON, so cross the representation boundary here while the UUID contract is
  # explicit instead of asking LogPromotion to infer UUIDs from byte length.
  defp canonicalize_generated_log_id(%{id: id} = row) when is_binary(id) do
    case Ecto.UUID.load(id) do
      {:ok, uuid} -> Map.put(row, :id, uuid)
      :error -> row
    end
  end

  defp canonicalize_generated_log_id(row), do: row
end
