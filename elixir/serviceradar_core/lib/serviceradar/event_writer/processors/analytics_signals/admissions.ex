defmodule ServiceRadar.EventWriter.Processors.AnalyticsSignals.Admissions do
  @moduledoc false

  alias ServiceRadar.Ash.NotificationQueue
  alias ServiceRadar.EventWriter.AlertAdmissionBacklog
  alias ServiceRadar.EventWriter.Processors.AnalyticsSignals.EventStore
  alias ServiceRadar.EventWriter.Processors.AnalyticsSignals.Occurrences
  alias ServiceRadar.EventWriter.Processors.AnalyticsSignals.Rows
  alias ServiceRadar.EventWriter.Processors.AnalyticsSignals.Schema
  alias ServiceRadar.Observability.StatefulEvaluationLedger

  @occurrence_key Schema.occurrence_key()

  @delivered_envelope_key Schema.delivered_envelope_key()

  # A series is admitted in `seq` order from its stored snapshots, one
  # occurrence per admission transaction that also deletes its pending row, and
  # stops at its first refusal. Message order sequences different series; the
  # first refusal stops the series after it too.
  #
  # A capacity or readiness refusal leaves the occurrences pending and fails no
  # message: their rows committed with the transition, so the next message of
  # the series or the drain admits them, and the refusal never consumes a
  # JetStream delivery. Any other refusal fails the messages that delivered an
  # unadmitted occurrence, so their redelivery continues the tail instead of
  # overtaking it. A node whose alert evaluation is not activated leaves the
  # series pending for an activated node and fails no message.
  def admit_pending_series(messages, series, owners_by_series, messages_by_event_id) do
    if AlertAdmissionBacklog.activated?(),
      do: admit_activated_series(messages, series, owners_by_series, messages_by_event_id),
      else: []
  end

  defp admit_activated_series(messages, series, owners_by_series, messages_by_event_id) do
    message_index = Map.new(Enum.with_index(messages))

    {failures, _halted} =
      series
      |> load_pending_occurrences()
      |> Enum.chunk_by(& &1.series)
      |> Enum.sort_by(fn occurrences ->
        occurrences
        |> series_owners(owners_by_series, messages_by_event_id)
        |> Enum.map(&Map.fetch!(message_index, &1))
        |> Enum.min(fn -> length(messages) end)
      end)
      |> Enum.reduce({[], nil}, fn occurrences, {failures, halted} ->
        result = if halted, do: {halted, occurrences}, else: admit_occurrences(occurrences)

        case result do
          :ok ->
            {failures, nil}

          {reason, unadmitted} ->
            if AlertAdmissionBacklog.retryable?(reason) do
              {failures, reason}
            else
              owners = unadmitted_owners(unadmitted, messages_by_event_id)
              {Enum.map(owners, &{&1, reason}) ++ failures, reason}
            end
        end
      end)

    Enum.reverse(failures)
  end

  defp series_owners([%{series: series} | _] = occurrences, owners_by_series, by_id) do
    Map.get(owners_by_series, series) || Enum.flat_map(occurrences, &occurrence_owners(&1, by_id))
  end

  # Only the messages that delivered an occurrence of the unadmitted tail fail,
  # so their redelivery continues it. A message whose own occurrences were all
  # admitted is acked; a tail no message in this batch delivered stays pending
  # for the next message of its series or the drain.
  defp unadmitted_owners(unadmitted, by_id) do
    unadmitted |> Enum.flat_map(&occurrence_owners(&1, by_id)) |> Enum.uniq()
  end

  # An anomaly transition is stored under its episode-transition id, and a
  # redelivery that emits no new transition carries only the delivered row's
  # id, so the occurrence is also owned through the delivered id it records.
  defp occurrence_owners(%{event_id: event_id, delivered_id: delivered_id}, by_id) do
    [event_id, EventStore.uuid_conflict_value(delivered_id)]
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
    |> Enum.flat_map(&Map.get(by_id, &1, []))
  end

  defp admit_occurrences([]), do: :ok

  defp admit_occurrences([occurrence | rest] = occurrences) do
    case admit_occurrence(occurrence) do
      :ok -> admit_occurrences(rest)
      :already_admitted -> admit_occurrences(rest)
      {:error, reason} -> {reason, occurrences}
    end
  end

  # The pending row is claimed under a row lock before the engine sees the
  # occurrence, so two workers admitting the same series (a redelivery racing
  # the first delivery, or the drain racing either) dispatch it once: the
  # second waits for the first transaction and finds the row gone if it was
  # admitted, or still pending if it rolled back. Waiting rather than skipping
  # a locked row keeps per-series FIFO; both walk a series in `seq` order and
  # hold one row at a time.
  #
  # A capacity or readiness refusal commits the prefix the inbox accepted, so
  # it is returned as a value and keeps the pending row for the admission that
  # continues it. Any other refusal accepted nothing and rolls back.
  defp admit_occurrence(%{occurrence_id: occurrence_id, record: record}) do
    fn ->
      ServiceRadar.Repo.transaction(fn ->
        if claim_pending_admission(occurrence_id) do
          evaluate_claimed_occurrence(occurrence_id, record)
        else
          :already_admitted
        end
      end)
    end
    |> NotificationQueue.with_queue()
    |> case do
      {:ok, :ok} -> :ok
      {:ok, :already_admitted} -> :already_admitted
      {:ok, {:error, reason}} -> {:error, reason}
      {:error, reason} -> {:error, reason}
    end
  end

  def drain_pending_admissions(opts \\ []) do
    if AlertAdmissionBacklog.activated?(), do: drain_activated_series(opts), else: 0
  end

  defp drain_activated_series(opts) do
    budget = %{
      page_size: Keyword.get(opts, :page_size, 100),
      max_admissions: Keyword.get(opts, :max_admissions, 1_000),
      deadline: System.monotonic_time(:millisecond) + Keyword.get(opts, :budget_ms, 30_000)
    }

    drain_series_from({0, 0, ""}, 0, budget)
  end

  defp drain_series_from({head, class_uid, series_key}, admitted, budget) do
    %{rows: page} =
      ServiceRadar.Repo.query!(
        """
        SELECT min(seq), class_uid, series_key
        FROM platform.lifecycle_pending_admissions
        WHERE lane = 'lifecycle'
        GROUP BY class_uid, series_key
        HAVING (min(seq), class_uid, series_key) > ($1::bigint, $2::int, $3::text)
        ORDER BY min(seq), class_uid, series_key
        LIMIT $4
        """,
        [head, class_uid, series_key, budget.page_size]
      )

    occurrences =
      page
      |> Enum.map(fn [_head, class_uid, series_key] -> {class_uid, series_key} end)
      |> load_pending_occurrences()
      |> Enum.group_by(& &1.series)

    result =
      Enum.reduce_while(page, admitted, fn [_head, class_uid, series_key], count ->
        if drain_exhausted?(count, budget) do
          {:halt, {:exhausted, count}}
        else
          {:cont, count + admit_series_prefix(Map.get(occurrences, {class_uid, series_key}, []))}
        end
      end)

    case result do
      {:exhausted, count} ->
        count

      count when length(page) < budget.page_size ->
        count

      count ->
        [last_head, last_class, last_key] = List.last(page)
        drain_series_from({last_head, last_class, last_key}, count, budget)
    end
  end

  defp drain_exhausted?(admitted, budget) do
    admitted >= budget.max_admissions or System.monotonic_time(:millisecond) >= budget.deadline
  end

  defp admit_series_prefix(occurrences) do
    Enum.reduce_while(occurrences, 0, fn occurrence, count ->
      case admit_occurrence(occurrence) do
        :ok -> {:cont, count + 1}
        :already_admitted -> {:cont, count}
        {:error, _reason} -> {:halt, count}
      end
    end)
  end

  def lifecycle_series(rows) do
    rows
    |> Enum.filter(&Rows.alert_evaluation_event_row?/1)
    |> Enum.map(&Occurrences.series_ref/1)
    |> Enum.filter(fn
      {class_uid, key} when is_integer(class_uid) and is_binary(key) and key != "" -> true
      _ -> false
    end)
    |> Enum.uniq()
  end

  defp load_pending_occurrences([]), do: []

  defp load_pending_occurrences(series) do
    %{rows: rows} =
      ServiceRadar.Repo.query!(
        """
        SELECT occurrence_id::text, class_uid, series_key, event_id::text, occurrence
        FROM platform.lifecycle_pending_admissions
        WHERE lane = 'lifecycle' AND (class_uid, series_key) IN (
          SELECT * FROM unnest($1::int[], $2::text[])
        )
        ORDER BY class_uid, series_key, seq
        """,
        [Enum.map(series, &elem(&1, 0)), Enum.map(series, &elem(&1, 1))]
      )

    Enum.map(rows, fn [occurrence_id, class_uid, series_key, event_id, occurrence] ->
      {delivered_id, payload} = Map.pop(occurrence, @delivered_envelope_key)

      %{
        occurrence_id: occurrence_id,
        series: {class_uid, series_key},
        event_id: event_id,
        delivered_id: delivered_id,
        record: restore_occurrence(payload, occurrence_id)
      }
    end)
  end

  defp restore_occurrence(occurrence, occurrence_id) do
    occurrence
    |> AlertAdmissionBacklog.restore()
    |> Map.put(@occurrence_key, occurrence_id)
  end

  defp evaluate_claimed_occurrence(occurrence_id, record) do
    case StatefulEvaluationLedger.evaluate_events([record]) do
      :ok ->
        release_pending_admission(occurrence_id)

      {:error, reason} = refused ->
        if AlertAdmissionBacklog.retryable?(reason),
          do: refused,
          else: ServiceRadar.Repo.rollback(reason)
    end
  end

  defp claim_pending_admission(occurrence_id) do
    %{num_rows: num_rows} =
      ServiceRadar.Repo.query!(
        """
        SELECT 1 FROM platform.lifecycle_pending_admissions
        WHERE occurrence_id = ($1::text)::uuid
        FOR UPDATE
        """,
        [occurrence_id]
      )

    num_rows == 1
  end

  defp release_pending_admission(occurrence_id) do
    ServiceRadar.Repo.query!(
      "DELETE FROM platform.lifecycle_pending_admissions WHERE occurrence_id = ($1::text)::uuid",
      [occurrence_id]
    )

    :ok
  end
end
