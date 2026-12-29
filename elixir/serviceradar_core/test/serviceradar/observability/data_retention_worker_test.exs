defmodule ServiceRadar.Observability.DataRetentionWorkerTest do
  use ServiceRadar.DataCase, async: false

  import ExUnit.CaptureLog

  alias Ecto.Adapters.SQL
  alias ServiceRadar.Observability.DataRetentionWorker
  alias ServiceRadar.Repo

  @moduletag :integration

  @high_volume_hypertables ~w(
    otel_traces
    logs
    otel_metrics
    otel_metric_points
    ocsf_events
    capacity_forecasts
  )

  setup do
    assert present_hypertables() == Enum.sort(@high_volume_hypertables)
    :ok
  end

  test "ocsf events migration keeps a creation-time 14-day retention policy" do
    assert primary_key_columns("ocsf_events") == ["time", "id"]
    assert hypertable_drop_after("ocsf_events") == "14 days"
  end

  test "worker reconciles default retention and chunk intervals for high-volume hypertables" do
    log =
      capture_log(fn ->
        assert :ok = DataRetentionWorker.reconcile_timescale_tables([])
      end)

    refute log =~ "Failed to reconcile Timescale"

    for {table, expected_drop_after, expected_chunk_hours} <- [
          {"otel_traces", "3 days", 1.0},
          {"logs", "30 days", 6.0},
          {"otel_metrics", "30 days", 24.0},
          {"otel_metric_points", "30 days", 6.0},
          {"ocsf_events", "14 days", 6.0},
          {"capacity_forecasts", "395 days", 24.0}
        ] do
      assert hypertable_drop_after(table) == expected_drop_after, table
      assert chunk_interval_hours(table) == expected_chunk_hours, table
    end
  end

  # A second reconciliation in the same sandbox would still hold the default
  # policy locks while waiting for a running Timescale refresh job to finish.
  test "worker reconciles configured retention and chunk intervals for high-volume hypertables" do
    override_log =
      capture_log(fn ->
        assert :ok =
                 DataRetentionWorker.reconcile_timescale_tables(
                   otel_traces_retention_days: 5,
                   otel_traces_chunk_interval_hours: 2,
                   logs_retention_days: 12,
                   logs_chunk_interval_hours: 4,
                   otel_metrics_retention_days: 15,
                   otel_metrics_chunk_interval_hours: 12,
                   otel_metric_points_retention_days: 16,
                   otel_metric_points_chunk_interval_hours: 3,
                   ocsf_events_retention_days: 19,
                   ocsf_events_chunk_interval_hours: 8,
                   capacity_forecasts_retention_days: 45,
                   capacity_forecasts_chunk_interval_hours: 12
                 )
      end)

    refute override_log =~ "Failed to reconcile Timescale"

    for {table, expected_drop_after, expected_chunk_hours} <- [
          {"otel_traces", "5 days", 2.0},
          {"logs", "12 days", 4.0},
          {"otel_metrics", "15 days", 12.0},
          {"otel_metric_points", "16 days", 3.0},
          {"ocsf_events", "19 days", 8.0},
          {"capacity_forecasts", "45 days", 12.0}
        ] do
      assert hypertable_drop_after(table) == expected_drop_after, table
      assert chunk_interval_hours(table) == expected_chunk_hours, table
    end
  end

  test "worker prunes expired seasonal disposition states in maintenance" do
    source = "data-retention-worker-test-#{System.unique_integer([:positive])}"

    SQL.query!(
      Repo,
      """
      INSERT INTO platform.seasonal_disposition_chronological_states (
        source, series_key, dow, hod, consecutive_anomalous,
        expires_at, inserted_at, updated_at
      )
      VALUES
        ($1, 'series/expired', 1, 1, 0,
         (now() AT TIME ZONE 'utc') - INTERVAL '1 hour',
         (now() AT TIME ZONE 'utc') - INTERVAL '2 hours',
         (now() AT TIME ZONE 'utc') - INTERVAL '2 hours'),
        ($1, 'series/live', 1, 2, 0,
         (now() AT TIME ZONE 'utc') + INTERVAL '1 hour',
         (now() AT TIME ZONE 'utc'),
         (now() AT TIME ZONE 'utc'))
      """,
      [source]
    )

    log =
      capture_log(fn ->
        assert :ok = DataRetentionWorker.perform(%Oban.Job{})
      end)

    refute log =~ "Failed to prune expired seasonal disposition states"

    %{rows: rows} =
      SQL.query!(
        Repo,
        """
        SELECT series_key
        FROM platform.seasonal_disposition_chronological_states
        WHERE source = $1
        ORDER BY series_key
        """,
        [source]
      )

    assert rows == [["series/live"]]
  end

  defp present_hypertables do
    %{rows: rows} =
      SQL.query!(
        Repo,
        """
        SELECT hypertable_name
        FROM timescaledb_information.hypertables
        WHERE hypertable_schema = 'platform' AND hypertable_name = ANY($1)
        ORDER BY hypertable_name
        """,
        [@high_volume_hypertables]
      )

    List.flatten(rows)
  end

  defp primary_key_columns(table) do
    %{rows: rows} =
      SQL.query!(
        Repo,
        """
        SELECT a.attname
        FROM pg_constraint c
        JOIN pg_class t ON t.oid = c.conrelid
        JOIN pg_namespace n ON n.oid = t.relnamespace
        JOIN LATERAL unnest(c.conkey) WITH ORDINALITY AS k(attnum, ord) ON true
        JOIN pg_attribute a ON a.attrelid = t.oid AND a.attnum = k.attnum
        WHERE c.contype = 'p'
          AND n.nspname = 'platform'
          AND t.relname = $1
        ORDER BY k.ord
        """,
        [table]
      )

    List.flatten(rows)
  end

  defp hypertable_drop_after(table) do
    %{rows: [[drop_after]]} =
      SQL.query!(
        Repo,
        """
        SELECT config->>'drop_after'
        FROM timescaledb_information.jobs
        WHERE proc_name = 'policy_retention'
          AND hypertable_schema = 'platform'
          AND hypertable_name = $1
        """,
        [table]
      )

    drop_after
  end

  defp chunk_interval_hours(table) do
    %{rows: [[hours]]} =
      SQL.query!(
        Repo,
        """
        SELECT (extract(epoch FROM time_interval) / 3600)::float8
        FROM timescaledb_information.dimensions
        WHERE hypertable_schema = 'platform'
          AND hypertable_name = $1
          AND dimension_number = 1
        """,
        [table]
      )

    hours
  end
end
