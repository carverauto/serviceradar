defmodule ServiceRadar.EventWriter.Processors.AnalyticsSignals.Occurrences do
  @moduledoc false

  alias ServiceRadar.EventWriter.AlertAdmissionBacklog
  alias ServiceRadar.EventWriter.Processors.AnalyticsSignals.Evaluation
  alias ServiceRadar.EventWriter.Processors.AnalyticsSignals.EventStore
  alias ServiceRadar.EventWriter.Processors.AnalyticsSignals.Rows
  alias ServiceRadar.EventWriter.Processors.AnalyticsSignals.Schema
  alias ServiceRadar.EventWriter.Processors.AnomalyEpisodeRegistry
  alias ServiceRadar.EventWriter.StableId
  alias ServiceRadar.Observability.StatefulAlertEngine.Input

  require Logger

  @occurrence_key Schema.occurrence_key()

  @source_key Schema.source_key()

  @delivered_envelope_key Schema.delivered_envelope_key()

  # Occurrence ids are distinct from a reused event row id. The id is a pure
  # function of the event as delivered (id, the JetStream message identity,
  # observed time before lifecycle pinning, finding version, status) and of the
  # stored state it transitions from, so a redelivery finds the same pending
  # row and the inbox continues after the committed prefix, while a finding
  # that re-enters an earlier state is a new occurrence.
  def stamp_new_occurrence(row, prior \\ nil) do
    if Rows.alert_evaluation_event_row?(row),
      do: Map.put(row, @occurrence_key, lifecycle_occurrence_id(row, prior)),
      else: row
  end

  def put_source_identity(row, message) do
    with true <- Rows.inventory_vulnerability_lifecycle_row?(row),
         identity when is_binary(identity) <-
           StableId.message_identity(Map.get(message, :metadata)) do
      Map.put(row, @source_key, identity)
    else
      _ -> row
    end
  end

  defp lifecycle_occurrence_id(row, prior) do
    [
      "alert-evaluation-occurrence:v3|",
      EventStore.ocsf_event_id_key(row) || "",
      "|",
      row |> Map.get(@source_key) |> to_string(),
      "|",
      prior_lifecycle_state(prior),
      "|",
      row |> Map.get(:time) |> EventStore.time_conflict_value() |> to_string(),
      "|",
      row |> Rows.row_value("finding_version") |> to_string(),
      "|",
      row |> Map.get(:status) |> to_string()
    ]
    |> StableId.uuid()
    |> Ecto.UUID.load!()
  end

  defp prior_lifecycle_state(%{status: status, time: time}),
    do: "#{status}@#{EventStore.time_conflict_value(time)}"

  defp prior_lifecycle_state(_prior), do: "none"

  defp series_key_of(row) do
    metadata = Map.get(row, :metadata) || Map.get(row, "metadata") || %{}
    unmapped = Map.get(row, :unmapped) || Map.get(row, "unmapped") || %{}
    service_radar = Map.get(metadata, "service_radar") || %{}
    detection = Map.get(metadata, "detection_finding") || %{}
    anomaly = Map.get(unmapped, "anomaly") || %{}

    Enum.find_value(
      [
        service_radar["series_key"],
        detection["series_key"],
        anomaly["series_key"],
        unmapped["series_key"]
      ],
      fn
        value when is_binary(value) and value != "" -> value
        _ -> nil
      end
    )
  end

  def series_ref(row),
    do: {Map.get(row, :class_uid), series_key_of(row) || EventStore.ocsf_event_id_key(row)}

  # Each occurrence gets its own row in event-time order, same-time rows in
  # batch order, so `seq` is the series' FIFO. A redelivery conflicts on the
  # occurrence id and changes nothing. A node whose alert evaluation is not
  # activated evaluates nothing, so it queues nothing either.
  def insert_pending_admissions(rows, batch_rows) do
    position =
      batch_rows
      |> Enum.with_index()
      |> Enum.reverse()
      |> Map.new(fn {row, index} -> {EventStore.ocsf_event_id_key(row), index} end)

    entries =
      rows
      |> Enum.sort_by(
        &{EventStore.time_conflict_value(Map.get(&1, :time)),
         Map.get(position, EventStore.ocsf_event_id_key(&1))}
      )
      |> Enum.flat_map(&pending_entry/1)

    if entries != [] and AlertAdmissionBacklog.activated?() do
      ServiceRadar.Repo.query!(
        """
        INSERT INTO platform.lifecycle_pending_admissions (
          occurrence_id, lane, class_uid, series_key, event_time, event_id, occurrence
        )
        SELECT occurrence_id, 'lifecycle', class_uid, series_key, event_time, event_id,
               occurrence::jsonb
        FROM unnest(
          $1::uuid[], $2::int[], $3::text[], $4::timestamptz[], $5::uuid[], $6::text[]
        ) WITH ORDINALITY
          AS entry(occurrence_id, class_uid, series_key, event_time, event_id, occurrence, position)
        ORDER BY position
        ON CONFLICT (occurrence_id) DO NOTHING
        """,
        Enum.map(0..5, fn index -> Enum.map(entries, &elem(&1, index)) end)
      )
    end

    :ok
  end

  defp pending_entry(row) do
    with occurrence_id when is_binary(occurrence_id) <-
           EventStore.uuid_to_binary(Map.get(row, @occurrence_key)),
         {class_uid, series_key} when is_integer(class_uid) and is_binary(series_key) <-
           series_ref(row),
         %DateTime{} = time <- EventStore.normalize_existing_time(Map.get(row, :time)),
         event_id when is_binary(event_id) <-
           EventStore.uuid_to_binary(EventStore.ocsf_event_id_key(row)),
         {:ok, %{payload: payload}} <- occurrence_snapshot(row) do
      envelope =
        put_delivered_envelope(
          payload,
          Map.get(row, AnomalyEpisodeRegistry.delivered_event_id_key())
        )

      [{occurrence_id, class_uid, series_key, time, event_id, Jason.encode!(envelope)}]
    else
      {:error, reason} ->
        Logger.warning("Skipping alert evaluation for an unencodable lifecycle occurrence",
          reason: inspect(reason, limit: 10, printable_limit: 200),
          event_id: inspect(EventStore.ocsf_event_id_key(row))
        )

        []

      _ ->
        []
    end
  end

  # The snapshot is exactly the payload the inbox would accept for this
  # occurrence, validated now so a stored row can never be unadmittable.
  defp occurrence_snapshot(row) do
    [evaluation_row] =
      Evaluation.alert_evaluation_rows([
        Map.drop(row, [@source_key, AnomalyEpisodeRegistry.delivered_event_id_key()])
      ])

    Input.prepare(:event, evaluation_row)
  end

  # The delivered row id that ties a redelivery to this occurrence is admission
  # bookkeeping: it rides on the pending row's envelope, never in the event.
  defp put_delivered_envelope(payload, delivered_id) when is_binary(delivered_id),
    do: Map.put(payload, @delivered_envelope_key, delivered_id)

  defp put_delivered_envelope(payload, _delivered_id), do: payload
end
