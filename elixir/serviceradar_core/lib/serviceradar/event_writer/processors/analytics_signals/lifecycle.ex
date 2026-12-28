defmodule ServiceRadar.EventWriter.Processors.AnalyticsSignals.Lifecycle do
  @moduledoc false

  alias ServiceRadar.Automation.Northbound.EventHandlerRunner
  alias ServiceRadar.EventWriter.Processors.AnalyticsSignals.Evaluation
  alias ServiceRadar.EventWriter.Processors.AnalyticsSignals.EventStore
  alias ServiceRadar.EventWriter.Processors.AnalyticsSignals.Fields
  alias ServiceRadar.EventWriter.Processors.AnalyticsSignals.Occurrences
  alias ServiceRadar.EventWriter.Processors.AnalyticsSignals.Rows
  alias ServiceRadar.EventWriter.Processors.AnalyticsSignals.Schema
  alias ServiceRadar.Observability.AdvisoryLocks

  require Logger

  @ocsf_vulnerability_finding_type_uid Schema.ocsf_vulnerability_finding_type_uid()
  @ocsf_vulnerability_finding_update_type_uid 200_202

  @ocsf_vulnerability_finding_close_type_uid Schema.ocsf_vulnerability_finding_close_type_uid()
  @inventory_vulnerability_lifecycle_lock_prefix "serviceradar:inventory-vulnerability-lifecycle:"

  @ocsf_event_conflict_target Schema.ocsf_event_conflict_target()

  @occurrence_key Schema.occurrence_key()

  @ocsf_event_replace_fields Schema.ocsf_event_replace_fields()

  def record_inventory_vulnerability_ocsf_events([]), do: {[], []}

  def record_inventory_vulnerability_ocsf_events(rows) when is_list(rows) do
    rows =
      rows
      |> Enum.sort_by(&finding_version_sort_key/1)
      |> EventStore.dedupe_rows_by_conflict_key(&EventStore.ocsf_event_id_key/1)

    # Transition detection reads the prior row before replacing it. Serialize that
    # read/write pair by stable event identity so concurrent redeliveries cannot
    # both observe the same prior state and publish the same transition.
    {:ok, recorded} =
      ServiceRadar.Repo.transaction(fn ->
        acquire_inventory_vulnerability_lifecycle_locks(rows)
        record_inventory_vulnerability_ocsf_events_locked(rows)
      end)

    recorded
  end

  defp record_inventory_vulnerability_ocsf_events_locked(rows) do
    existing = existing_inventory_vulnerability_lifecycle(rows)

    rows = Enum.reject(rows, &pending_equal_version?(&1, existing))

    aligned_rows =
      rows
      |> Enum.filter(&persist_inventory_vulnerability_lifecycle?(&1, existing))
      |> Enum.map(
        &(&1
          |> Occurrences.stamp_new_occurrence(Map.get(existing, EventStore.ocsf_event_id_key(&1)))
          |> prepare_inventory_vulnerability_lifecycle(existing))
      )
      |> EventStore.dedupe_rows_by_conflict_key(&EventStore.ocsf_event_conflict_key/1)

    transition_keys =
      aligned_rows
      |> Enum.filter(&inventory_vulnerability_transition?(&1, existing))
      |> MapSet.new(&EventStore.ocsf_event_conflict_key/1)

    aligned_rows =
      Enum.map(aligned_rows, fn row ->
        if MapSet.member?(transition_keys, EventStore.ocsf_event_conflict_key(row)),
          do: row,
          else: Map.delete(row, @occurrence_key)
      end)

    {_count, upserted_rows} =
      EventStore.insert_ocsf_rows(aligned_rows,
        on_conflict: {:replace, @ocsf_event_replace_fields},
        conflict_target: @ocsf_event_conflict_target,
        returning: @ocsf_event_conflict_target
      )

    upserted_keys = MapSet.new(Enum.map(upserted_rows, &EventStore.ocsf_event_conflict_key/1))

    persisted =
      aligned_rows
      |> Enum.filter(&MapSet.member?(upserted_keys, EventStore.ocsf_event_conflict_key(&1)))
      |> EventStore.dedupe_rows_by_conflict_key(&EventStore.ocsf_event_conflict_key/1)

    transitions =
      Enum.filter(
        persisted,
        &MapSet.member?(transition_keys, EventStore.ocsf_event_conflict_key(&1))
      )

    {persisted, transitions}
  end

  defp acquire_inventory_vulnerability_lifecycle_locks(rows) do
    # One statement for the whole chunk, keys taken in array order: the same
    # sorted acquisition order the per-key loop kept (a stable order prevents
    # two overlapping batches from deadlocking each other), without a round
    # trip per assessment.
    rows
    |> Enum.map(&EventStore.ocsf_event_id_key/1)
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
    |> Enum.sort()
    |> Enum.map(&{:exclusive, @inventory_vulnerability_lifecycle_lock_prefix <> &1})
    |> AdvisoryLocks.acquire_ordered!()
  end

  defp existing_inventory_vulnerability_lifecycle(rows) do
    ids =
      rows
      |> Enum.map(&EventStore.ocsf_event_id_key/1)
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()
      |> Enum.map(&EventStore.uuid_to_binary/1)
      |> Enum.reject(&is_nil/1)

    if ids == [] do
      %{}
    else
      sql = """
      SELECT DISTINCT ON (events.id) events.id::text, events.time, events.status,
        events.unmapped ->> 'finding_version',
        EXISTS (
          SELECT 1 FROM platform.lifecycle_pending_admissions AS pending
          WHERE pending.lane = 'lifecycle' AND pending.event_id = events.id
        )
      FROM platform.ocsf_events AS events
      WHERE events.id = ANY($1::uuid[])
      ORDER BY events.id, events.time ASC
      """

      %{rows: result_rows} = ServiceRadar.Repo.query!(sql, [ids])

      Map.new(result_rows, fn [id, time, status, version, pending?] ->
        {EventStore.uuid_conflict_value(id),
         %{
           time: EventStore.normalize_existing_time(time),
           status: status,
           version: parse_finding_version(version),
           pending?: pending?
         }}
      end)
    end
  end

  defp inventory_vulnerability_transition?(row, existing) do
    new_status = vulnerability_lifecycle_status(Map.get(row, :status))

    case Map.get(existing, EventStore.ocsf_event_id_key(row)) do
      nil -> new_status == :open
      %{status: old_status} -> vulnerability_lifecycle_status(old_status) != new_status
    end
  end

  # A versioned event applies only when it is newer than the stored one, so a
  # close that arrives before its open is kept (as a closed finding) and a
  # delayed or duplicate open older than the stored close cannot reopen it.
  # Events without a version are older than any versioned one; between two of
  # them arrival order decides, as before versions existed.
  defp persist_inventory_vulnerability_lifecycle?(row, existing) do
    new_status = vulnerability_lifecycle_status(Map.get(row, :status))
    new_version = row_finding_version(row)

    case Map.get(existing, EventStore.ocsf_event_id_key(row)) do
      nil ->
        new_status == :open or new_version != nil

      %{status: old_status, version: nil} when new_version == nil ->
        old_status = vulnerability_lifecycle_status(old_status)
        not (old_status == :resolved and new_status == :resolved)

      %{version: nil} ->
        true

      %{version: _old_version} when new_version == nil ->
        false

      %{version: old_version} ->
        DateTime.after?(new_version, old_version)
    end
  end

  defp pending_equal_version?(row, existing) do
    case Map.get(existing, EventStore.ocsf_event_id_key(row)) do
      %{status: status} = marker ->
        marker.pending? and equal_finding_version?(row, marker) and
          vulnerability_lifecycle_status(status) ==
            vulnerability_lifecycle_status(Map.get(row, :status))

      _ ->
        false
    end
  end

  defp equal_finding_version?(row, %{version: %DateTime{} = stored}) do
    case row_finding_version(row) do
      %DateTime{} = version -> DateTime.compare(version, stored) == :eq
      _ -> false
    end
  end

  defp equal_finding_version?(row, %{version: nil}), do: row_finding_version(row) == nil
  defp equal_finding_version?(_row, _marker), do: false

  defp row_finding_version(row), do: parse_finding_version(Rows.row_value(row, "finding_version"))

  defp parse_finding_version(version) when is_binary(version) do
    case DateTime.from_iso8601(version) do
      {:ok, datetime, _offset} -> datetime
      _invalid -> nil
    end
  end

  defp parse_finding_version(_version), do: nil

  defp finding_version_sort_key(row) do
    case row_finding_version(row) do
      nil -> {0, 0}
      version -> {1, DateTime.to_unix(version, :microsecond)}
    end
  end

  defp prepare_inventory_vulnerability_lifecycle(row, existing) do
    existing_row = Map.get(existing, EventStore.ocsf_event_id_key(row))

    row =
      case existing_row do
        %{time: %DateTime{} = time} -> %{row | time: time}
        _ -> row
      end

    case {existing_row, vulnerability_lifecycle_status(Map.get(row, :status))} do
      {nil, :open} ->
        %{
          row
          | activity_id: 1,
            activity_name: "Create",
            type_uid: @ocsf_vulnerability_finding_type_uid
        }

      {_existing, :open} ->
        %{
          row
          | activity_id: 2,
            activity_name: "Update",
            type_uid: @ocsf_vulnerability_finding_update_type_uid
        }

      {_existing, :resolved} ->
        %{
          row
          | activity_id: 3,
            activity_name: "Close",
            type_uid: @ocsf_vulnerability_finding_close_type_uid
        }

      _ ->
        row
    end
  end

  defp vulnerability_lifecycle_status(status) when is_binary(status) do
    case Fields.normalize_event_type(status) do
      value when value in ["open", "active"] -> :open
      value when value in ["resolved", "closed", "fixed", "not_affected"] -> :resolved
      value -> value
    end
  end

  defp vulnerability_lifecycle_status(status), do: status

  def dispatch_northbound_inventory_transitions(ocsf_rows) when is_list(ocsf_rows) do
    ocsf_rows
    |> Enum.filter(&Rows.inventory_vulnerability_lifecycle_row?/1)
    |> Enum.each(&dispatch_northbound_inventory_transition/1)
  end

  defp dispatch_northbound_inventory_transition(row) do
    event = row |> Map.drop(Rows.admission_keys()) |> Evaluation.alert_evaluation_row()

    case northbound_event_handler_runner().handle_event(event) do
      {:ok, _results} ->
        :ok

      result ->
        Logger.warning("Failed to run northbound event handlers for inventory transition",
          event_id: Map.get(event, :id),
          reason: inspect(result)
        )
    end
  rescue
    exception ->
      Logger.warning("Failed to run northbound event handlers for inventory transition",
        event_id: EventStore.ocsf_event_id_key(row),
        reason: Exception.format(:error, exception, __STACKTRACE__)
      )

      :ok
  catch
    kind, reason ->
      Logger.warning("Failed to run northbound event handlers for inventory transition",
        event_id: EventStore.ocsf_event_id_key(row),
        reason: Exception.format(kind, reason, __STACKTRACE__)
      )

      :ok
  end

  defp northbound_event_handler_runner do
    Application.get_env(
      :serviceradar_core,
      :northbound_event_handler_runner,
      EventHandlerRunner
    )
  end
end
