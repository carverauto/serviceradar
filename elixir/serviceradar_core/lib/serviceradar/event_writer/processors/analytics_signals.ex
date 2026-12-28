defmodule ServiceRadar.EventWriter.Processors.AnalyticsSignals do
  @moduledoc """
  Processor for SIEM, inventory, and prediction lifecycle signals.

  This processor normalizes external events into a common causal envelope and
  persists them as OCSF events so downstream topology overlays can evaluate
  causality from a durable source. Insert-only events go to the one store
  events are read from (`Destination.warehouse?/1`). Lifecycle events
  (inventory vulnerability findings, causal predictions) keep their CNPG
  `ocsf_events` row, which is their transition state, and are also loaded into
  the warehouse when events are routed there.

  Supported subjects include `siem.events.>` and `signals.analytics.>`.
  """

  alias ServiceRadar.Analytics.StarRocks.Destination
  alias ServiceRadar.EventWriter.BulkInsert
  alias ServiceRadar.EventWriter.Processors.AnalyticsSignals.Admissions
  alias ServiceRadar.EventWriter.Processors.AnalyticsSignals.Anomaly
  alias ServiceRadar.EventWriter.Processors.AnalyticsSignals.DatabaseErrors
  alias ServiceRadar.EventWriter.Processors.AnalyticsSignals.Evaluation
  alias ServiceRadar.EventWriter.Processors.AnalyticsSignals.EventStore
  alias ServiceRadar.EventWriter.Processors.AnalyticsSignals.Lifecycle
  alias ServiceRadar.EventWriter.Processors.AnalyticsSignals.Occurrences
  alias ServiceRadar.EventWriter.Processors.AnalyticsSignals.Parser
  alias ServiceRadar.EventWriter.Processors.AnalyticsSignals.Rows
  alias ServiceRadar.EventWriter.Processors.AnalyticsSignals.Schema
  alias ServiceRadar.EventWriter.Processors.AnomalyEpisodeRegistry
  alias ServiceRadar.Observability.CausalPubSub
  alias ServiceRadar.Observability.StatefulEvaluationLedger

  require Logger

  @ocsf_event_conflict_target Schema.ocsf_event_conflict_target()

  @ocsf_event_replace_fields Schema.ocsf_event_replace_fields()

  defdelegate table_name(), to: EventStore

  def process_batch(messages) do
    DatabaseErrors.with_statement_error_tracking(fn ->
      do_process_batch(messages)
    end)
  end

  defp do_process_batch(messages) do
    parsed_pairs =
      Enum.flat_map(messages, fn message ->
        case Parser.parse_components(message) do
          nil -> []
          components -> [{message, components}]
        end
      end)

    if parsed_pairs == [] do
      {:ok, 0}
    else
      tagged_ocsf =
        Enum.flat_map(parsed_pairs, fn {message, components} ->
          %{
            normalized: normalized,
            payload: payload,
            raw_data: raw_data,
            metadata: metadata
          } = components

          case Parser.build_ocsf_event_row(normalized, payload, raw_data, metadata) do
            nil -> []
            row -> [{message, Occurrences.put_source_identity(row, message)}]
          end
        end)

      all_ocsf_rows = Enum.map(tagged_ocsf, &elem(&1, 1))

      messages_by_event_id =
        Enum.group_by(
          tagged_ocsf,
          fn {_message, row} -> EventStore.ocsf_event_id_key(row) end,
          fn {message, _row} ->
            message
          end
        )

      owners_by_series =
        Enum.group_by(
          tagged_ocsf,
          fn {_message, row} -> Occurrences.series_ref(row) end,
          fn {message, _row} ->
            message
          end
        )

      warehouse_events? = Destination.warehouse?(:events)

      with {:ok,
            {bulk_ocsf_rows, bulk_ocsf_count, persisted_ocsf_rows, recorded_ocsf_events,
             pending_series}} <-
             AnomalyEpisodeRegistry.transaction(fn ->
               returned_rows = AnomalyEpisodeRegistry.transition_rows(all_ocsf_rows)

               {ash_rows, bulk_rows} = Enum.split_with(returned_rows, &Rows.ash_recorded_row?/1)

               bulk_rows =
                 bulk_rows
                 |> Enum.map(&Map.drop(&1, Rows.admission_keys()))
                 |> EventStore.dedupe_rows_by_conflict_key(&EventStore.ocsf_event_conflict_key/1)

               # Insert-only events are written to the one store events are
               # read from; the warehouse load runs after the transaction.
               count =
                 if warehouse_events?,
                   do: length(bulk_rows),
                   else: insert_rows(EventStore.table_name(), bulk_rows)

               # The transition and its pending admission row commit before
               # admission, so a refused inbox can never roll the transition back.
               {persisted, transitions} = record_ocsf_events(ash_rows)

               {bulk_rows, count, persisted, transitions,
                Admissions.lifecycle_series(all_ocsf_rows ++ returned_rows)}
             end) do
        lifecycle_failures =
          Admissions.admit_pending_series(
            messages,
            pending_series,
            owners_by_series,
            messages_by_event_id
          )

        warehouse =
          load_warehouse_events(
            warehouse_events?,
            bulk_ocsf_rows ++ Enum.map(persisted_ocsf_rows, &Map.drop(&1, Rows.admission_keys()))
          )

        Lifecycle.dispatch_northbound_inventory_transitions(recorded_ocsf_events)

        evaluation =
          bulk_ocsf_rows
          |> Evaluation.alert_evaluation_rows()
          |> StatefulEvaluationLedger.evaluate_once()

        Evaluation.report_anomaly_dispositions(recorded_ocsf_events)

        if bulk_ocsf_count > 0 or recorded_ocsf_events != [] do
          ocsf_count = bulk_ocsf_count + length(recorded_ocsf_events)
          CausalPubSub.broadcast_ingest(%{count: ocsf_count})
        end

        bulk_failures =
          case evaluation do
            :ok ->
              []

            {:error, reason} ->
              bulk_ocsf_rows
              |> Evaluation.alert_evaluation_rows()
              |> messages_for_rows(messages_by_event_id)
              |> Enum.map(&{&1, reason})
          end

        case warehouse do
          {:ok, _} ->
            finish_batch(messages, length(parsed_pairs), lifecycle_failures ++ bulk_failures)

          error ->
            if DatabaseErrors.transient_warehouse_failure?(error),
              do: transient_load(messages, lifecycle_failures ++ bulk_failures, error),
              else: error
        end
      end
    end
  end

  # A load that failed transiently fails every message, but a message that
  # already failed for its own reason keeps it.
  defp transient_load(_messages, [], failure), do: failure

  defp transient_load(messages, message_failures, {:error, reason}) do
    failed = Map.new(Enum.uniq_by(message_failures, &elem(&1, 0)))
    {:incomplete, 0, Enum.map(messages, &{&1, Map.get(failed, &1, reason)})}
  end

  @doc """
  Admits pending lifecycle occurrences of the series that have waited longest,
  so a series that gets no later message never strands an evaluation.

  Series are paged by `(min(seq), class_uid, series_key)`. Each series is
  admitted in `seq` order and stops at its first refusal, and the run moves on
  to the next series, so series stuck behind a saturated rule never starve the
  ones behind them. The run ends when every page is scanned, after
  `:max_admissions` admissions, or once `:budget_ms` has elapsed. Returns the
  number of occurrences admitted, which is 0 on a node whose alert evaluation is
  not activated: such a node leaves every pending occurrence in place.
  """
  @spec drain_pending_admissions(keyword()) :: non_neg_integer()
  defdelegate drain_pending_admissions(opts \\ []), to: Admissions

  defp messages_for_rows(rows, messages_by_event_id) do
    rows
    |> Enum.flat_map(fn row ->
      Map.get(messages_by_event_id, EventStore.ocsf_event_id_key(row), [])
    end)
    |> Enum.uniq()
  end

  defp finish_batch(_messages, count, []) do
    {:ok, count}
  end

  defp finish_batch(messages, count, failures) do
    failures = Enum.uniq_by(failures, &elem(&1, 0))

    if length(failures) == length(messages) do
      {:error, failures |> hd() |> elem(1)}
    else
      {:incomplete, count, failures}
    end
  end

  @doc false
  defdelegate handle_repo_query_telemetry(event, measurements, metadata, owner),
    to: DatabaseErrors

  def parse_message(%{data: data, metadata: metadata}) do
    case Parser.parse_components(%{data: data, metadata: metadata}) do
      %{normalized: normalized, payload: payload, raw_data: raw_data, metadata: row_metadata} ->
        Parser.build_ocsf_event_row(normalized, payload, raw_data, row_metadata)

      nil ->
        nil
    end
  end

  @doc false
  defdelegate alert_evaluation_rows(ocsf_rows), to: Evaluation

  defp insert_rows(_table, []), do: 0

  defp insert_rows(table, rows) when is_list(rows) do
    rows = EventStore.dedupe_rows_by_conflict_key(rows, &EventStore.ocsf_event_conflict_key/1)
    {count, _} = BulkInsert.insert_all(table, rows, on_conflict: :nothing, returning: false)

    count
  end

  # With events routed to the warehouse, insert-only events are loaded there
  # and nothing else. Lifecycle events (inventory vulnerability findings and
  # causal predictions) are the exception: their CNPG row is the state their
  # next transition is computed from and their pending admission commits with,
  # so it is kept, and the warehouse also gets the row so event readers see it.
  # A failed load fails the batch and JetStream redelivers it; the stable event
  # ids make the retry store nothing twice.
  defp load_warehouse_events(false, _rows), do: {:ok, :cnpg}
  defp load_warehouse_events(true, rows), do: Destination.persist_warehouse(:events, rows)

  # Returns `{persisted_rows, transition_rows}`. The warehouse copy has to mirror
  # everything CNPG actually holds, while downstream notification only wants the
  # rows whose state changed -- an upsert that replaces a row's fields without
  # changing its status is in the first set and not the second.
  defp record_ocsf_events([]), do: {[], []}

  defp record_ocsf_events(rows) when is_list(rows) do
    {valid_rows, invalid_rows} = Enum.split_with(rows, &EventStore.recordable_ocsf_row?/1)

    Enum.each(invalid_rows, fn row ->
      Logger.warning("Failed to record AnalyticsSignals OCSF event through bulk insert",
        reason: inspect(:missing_event_identity),
        event_id: inspect(row[:id])
      )
    end)

    {inventory_vulnerability_rows, other_rows} =
      Enum.split_with(valid_rows, &Rows.inventory_vulnerability_lifecycle_row?/1)

    {causal_rows, insert_only_rows} = Enum.split_with(other_rows, &Rows.causal_prediction_row?/1)

    {persisted_insert_only, insert_only_rows} = record_insert_only_ocsf_events(insert_only_rows)

    {persisted_inventory_vulnerability, inventory_vulnerability_rows} =
      Lifecycle.record_inventory_vulnerability_ocsf_events(inventory_vulnerability_rows)

    {persisted_causal, causal_rows} = record_causal_prediction_ocsf_events(causal_rows)

    persisted = persisted_insert_only ++ persisted_inventory_vulnerability ++ persisted_causal
    Occurrences.insert_pending_admissions(persisted, valid_rows)

    {persisted, insert_only_rows ++ inventory_vulnerability_rows ++ causal_rows}
  end

  defp record_insert_only_ocsf_events([]), do: {[], []}

  defp record_insert_only_ocsf_events(rows) when is_list(rows) do
    rows =
      rows
      |> EventStore.dedupe_rows_by_conflict_key(&EventStore.ocsf_event_conflict_key/1)
      |> Enum.map(&Occurrences.stamp_new_occurrence/1)

    # Raw insert is intentional: build_ocsf_event_row/4 creates DB-complete rows,
    # including id, time, and created_at; the former Ash action was not providing
    # load-bearing normalization on this hot path. `on_conflict: :nothing` keeps
    # the pending admission row written by the first delivery.
    {_count, inserted_rows} =
      EventStore.insert_ocsf_rows(rows,
        on_conflict: :nothing,
        conflict_target: @ocsf_event_conflict_target,
        returning: @ocsf_event_conflict_target
      )

    inserted_keys = MapSet.new(Enum.map(inserted_rows, &EventStore.ocsf_event_conflict_key/1))

    persisted =
      rows
      |> Enum.filter(&MapSet.member?(inserted_keys, EventStore.ocsf_event_conflict_key(&1)))
      |> EventStore.dedupe_rows_by_conflict_key(&EventStore.ocsf_event_conflict_key/1)

    {persisted, persisted}
  end

  defp record_causal_prediction_ocsf_events([]), do: {[], []}

  defp record_causal_prediction_ocsf_events(rows) when is_list(rows) do
    {rows, existing_id_keys} = EventStore.align_existing_ocsf_event_times_with_existing_ids(rows)

    rows =
      rows
      |> EventStore.dedupe_rows_by_conflict_key(&EventStore.ocsf_event_id_key/1)
      |> Enum.map(fn row ->
        if MapSet.member?(existing_id_keys, EventStore.ocsf_event_id_key(row)),
          do: row,
          else: Occurrences.stamp_new_occurrence(row)
      end)

    {_count, upserted_rows} =
      EventStore.insert_ocsf_rows(rows,
        on_conflict: {:replace, @ocsf_event_replace_fields},
        conflict_target: @ocsf_event_conflict_target,
        returning: @ocsf_event_conflict_target
      )

    upserted_keys = MapSet.new(Enum.map(upserted_rows, &EventStore.ocsf_event_conflict_key/1))

    persisted =
      rows
      |> Enum.filter(&MapSet.member?(upserted_keys, EventStore.ocsf_event_conflict_key(&1)))
      |> EventStore.dedupe_rows_by_conflict_key(&EventStore.ocsf_event_conflict_key/1)

    transitions =
      Enum.reject(persisted, &MapSet.member?(existing_id_keys, EventStore.ocsf_event_id_key(&1)))

    {persisted, transitions}
  end

  @doc false
  defdelegate align_existing_ocsf_event_times(rows, repo \\ ServiceRadar.Repo), to: EventStore

  # Map a persisted class-2004 anomaly OCSF row to the AnomalyDisposition.report_finding/2
  # shape. The canonical source_identity comes from metadata.service_radar (device_id is
  # the re-keyed canonical uid), and the FORWARDED edge spike peak from
  # finding_info.dimensions (episode_peak_value/episode_peak_at_unix_nano, emitted by the
  # anomaly add-on — see rust/anomaly-addon verdict.rs). Returns nil when the canonical id
  # or the forwarded peak is absent (report_finding/2 would `:ignore` it anyway).
  @doc false
  defdelegate anomaly_disposition_finding(row), to: Evaluation

  # B(i). Confirmation-aware severity clamp (defense-in-depth behind the A gate): an
  # unconfirmed pending breadcrumb is never allowed past Low (severity_id 2), regardless
  # of the producer's severity_id. A confirmed finding keeps its producer severity.
  @doc false
  defdelegate anomaly_detection_severity_id(normalized, payload), to: Anomaly
end
