defmodule ServiceRadarWebNG.Jobs.RefreshTraceSummariesWorkerTest do
  use ServiceRadarWebNG.DataCase, async: false

  alias Ecto.Adapters.SQL
  alias ServiceRadar.Jobs.RefreshTraceSummariesWorker, as: CoreWorker
  alias ServiceRadarWebNG.Jobs.RefreshTraceSummariesWorker

  @moduletag :web_ng_shared_fixture_db

  # Use ServiceRadar.Repo directly for SQL adapter operations
  @repo ServiceRadar.Repo

  # The worker's refresh lock is transaction-scoped, so a test that ran the worker
  # holds it until the sandbox rolls its transaction back, and the sandbox does that
  # after the test has exited. The next test's worker would then find the lock taken
  # and snooze. Take the lock here in its blocking form: the query returns once the
  # previous transaction is gone, and the worker's own attempt succeeds because it
  # runs in this same session.
  setup do
    SQL.query!(@repo, "SELECT pg_advisory_xact_lock(hashtextextended($1, 0))", [CoreWorker.watermark_key()])
    :ok
  end

  test "returns ok when tables are missing" do
    assert :ok = RefreshTraceSummariesWorker.perform(%Oban.Job{args: %{}})
  end

  test "performs incremental upsert when table exists with data" do
    # Keep the shared fixture's table and dependent objects inside DataCase's
    # transaction so the sandbox restores them when this test exits.
    SQL.query!(@repo, "DROP TABLE IF EXISTS otel_trace_summaries CASCADE", [])

    # Create the summaries table
    SQL.query!(
      @repo,
      """
      CREATE TABLE otel_trace_summaries (
        trace_id TEXT PRIMARY KEY,
        timestamp TIMESTAMPTZ,
        root_span_id TEXT,
        root_span_name TEXT,
        root_service_name TEXT,
        root_span_kind INT,
        start_time_unix_nano BIGINT,
        end_time_unix_nano BIGINT,
        duration_ms FLOAT8,
        status_code INT,
        status_message TEXT,
        service_set TEXT[],
        span_count BIGINT,
        error_count BIGINT,
        refreshed_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
      )
      """,
      []
    )

    assert :ok = RefreshTraceSummariesWorker.perform(%Oban.Job{args: %{}})
  end
end
