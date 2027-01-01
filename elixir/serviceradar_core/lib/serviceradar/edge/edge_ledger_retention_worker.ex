defmodule ServiceRadar.Edge.EdgeLedgerRetentionWorker do
  @moduledoc """
  Prunes expired rows from the edge-record ledger and delivery-slot tables in
  bounded batches:

    * `platform.edge_sweep_batch_slots`
    * `platform.edge_delivery_slots`
    * `platform.event_ledger`

  ## Retention Horizon

  The retention horizon (`retention_horizon_seconds/2`) is derived from the
  maximum of four protocol and broker limits rather than a guessed constant
  (the edge-record source streams have no `MaxAge`, so they add no component):

    1. The dead-letter stream's retention (`EventWriter.Config.edge_record_dead_letter_stream/0`).
    2. Standing output grant validity (`OutputGrants.max_lifetime_seconds/0`).
    3. The agent spool's retry horizon: the longer of standing-grant validity
       or the sweep lease horizon ceiling (`PipelineSettings.default_max_horizon_seconds/0`
       or any higher ceiling configured in `platform.edge_pipeline_settings`)
       plus `ContractRegistry`'s 3600s lease margin and `DeliveryGrants.ttl_seconds/0`.
    4. The late-admission window (`PipelineSettings.late_admission_max_age_seconds/0`)
       plus the clock tolerance: a late record may be PRIMARY only while the ledger still
       proves it was never applied, so the ledger outlives that window.

  `platform.edge_sweep_projected_rows` is not pruned: `20261127090000_drop_edge_sweep_projected_rows`
  replaced it with an empty, index-free stub that only a not-yet-upgraded core writes (#7069).

  ## Ledger Coverage

  The statement that deletes `event_ledger` rows also advances
  `platform.edge_ledger_coverage.complete_since` to the prune's cutoff, never backward
  (`ServiceRadar.Edge.LedgerCoverage`). Being one statement, coverage can never claim a row
  that is already gone.

  ## Authority History

  Ended intervals of `platform.edge_authority_history` older than the late window plus the
  clock tolerance are pruned in the same bounded batches; a record naming one then gets
  `history_unknown`, which is AUDIT. Open intervals and those that ended with
  `certificate_revoked` or `revoked_cause_unknown` are never pruned, so their records stay
  quarantine-only for good.

  ## Draining Registry Epoch Guard (#6356)

  `ServiceRadar.Edge.ContractRegistry` keeps a draining epoch in
  `state = 'draining'` while any scheduled sweep slot in
  `platform.sweep_execution_slots` inserted up to `draining_since + 3600s` still
  has an open collection window (`collection_expires > now`). Retention never
  deletes a slot or ledger row inserted during a draining epoch's window (up to
  `draining_since + 3600s`) or associated with a scheduled sweep execution slot
  whose collection window is still open.
  """

  use Oban.Worker,
    queue: :maintenance,
    max_attempts: 3,
    unique: [period: 1800, states: [:available, :scheduled, :executing, :retryable]]

  alias ServiceRadar.Edge.DeliveryGrants
  alias ServiceRadar.Edge.OutputGrants
  alias ServiceRadar.Edge.PipelineSettings
  alias ServiceRadar.Edge.RecordTrust
  alias ServiceRadar.EventWriter
  alias ServiceRadar.Repo

  require Logger

  @default_batch_size 5_000
  @default_max_batches 40
  @draining_epoch_lease_margin_seconds 3_600
  @ns_per_second 1_000_000_000

  @delete_sweep_batch_slots_sql """
  WITH candidates AS MATERIALIZED (
    SELECT candidate.ctid, candidate.inserted_at, candidate.execution_id
    FROM platform.edge_sweep_batch_slots AS candidate
    WHERE candidate.inserted_at < $1
      AND NOT EXISTS (
        SELECT 1
        FROM platform.edge_contract_registry_epochs AS epoch
        WHERE epoch.state = 'draining'
          AND epoch.draining_since IS NOT NULL
          AND candidate.inserted_at >= COALESCE(epoch.activated_at, epoch.created_at) - INTERVAL '300 seconds'
          AND candidate.inserted_at <= epoch.draining_since + ($3 * INTERVAL '1 second')
      )
    ORDER BY candidate.inserted_at ASC, candidate.ctid ASC
    LIMIT $4
  ),
  deleted AS (
    DELETE FROM platform.edge_sweep_batch_slots AS target
    WHERE target.ctid IN (
      SELECT candidate.ctid
      FROM candidates AS candidate
      WHERE NOT EXISTS (
        SELECT 1
        FROM platform.sweep_execution_slots AS slot
        WHERE slot.id = candidate.execution_id
          AND slot.state = 'scheduled'
          AND slot.collection_expires > $2
      )
    )
    RETURNING 1
  ),
  last_candidate AS (
    SELECT candidate.inserted_at, candidate.ctid::text AS ctid
    FROM candidates AS candidate
    ORDER BY candidate.inserted_at DESC, candidate.ctid DESC
    LIMIT 1
  )
  SELECT
    (SELECT count(*) FROM candidates) AS scanned,
    (SELECT count(*) FROM deleted) AS deleted,
    (SELECT inserted_at FROM last_candidate) AS cursor_ts,
    (SELECT ctid FROM last_candidate) AS cursor_ctid
  """

  @delete_sweep_batch_slots_from_cursor_sql """
  WITH candidates AS MATERIALIZED (
    SELECT candidate.ctid, candidate.inserted_at, candidate.execution_id
    FROM platform.edge_sweep_batch_slots AS candidate
    WHERE candidate.inserted_at < $1
      AND candidate.inserted_at >= $5
      AND (candidate.inserted_at > $5 OR candidate.ctid > $6::tid)
      AND NOT EXISTS (
        SELECT 1
        FROM platform.edge_contract_registry_epochs AS epoch
        WHERE epoch.state = 'draining'
          AND epoch.draining_since IS NOT NULL
          AND candidate.inserted_at >= COALESCE(epoch.activated_at, epoch.created_at) - INTERVAL '300 seconds'
          AND candidate.inserted_at <= epoch.draining_since + ($3 * INTERVAL '1 second')
      )
    ORDER BY candidate.inserted_at ASC, candidate.ctid ASC
    LIMIT $4
  ),
  deleted AS (
    DELETE FROM platform.edge_sweep_batch_slots AS target
    WHERE target.ctid IN (
      SELECT candidate.ctid
      FROM candidates AS candidate
      WHERE NOT EXISTS (
        SELECT 1
        FROM platform.sweep_execution_slots AS slot
        WHERE slot.id = candidate.execution_id
          AND slot.state = 'scheduled'
          AND slot.collection_expires > $2
      )
    )
    RETURNING 1
  ),
  last_candidate AS (
    SELECT candidate.inserted_at, candidate.ctid::text AS ctid
    FROM candidates AS candidate
    ORDER BY candidate.inserted_at DESC, candidate.ctid DESC
    LIMIT 1
  )
  SELECT
    (SELECT count(*) FROM candidates) AS scanned,
    (SELECT count(*) FROM deleted) AS deleted,
    (SELECT inserted_at FROM last_candidate) AS cursor_ts,
    (SELECT ctid FROM last_candidate) AS cursor_ctid
  """

  @delete_delivery_slots_sql """
  WITH candidates AS MATERIALIZED (
    SELECT candidate.ctid, candidate.inserted_at, candidate.network_scope_id, candidate.event_id
    FROM platform.edge_delivery_slots AS candidate
    WHERE candidate.inserted_at < $1
      AND NOT EXISTS (
        SELECT 1
        FROM platform.edge_contract_registry_epochs AS epoch
        WHERE epoch.state = 'draining'
          AND epoch.draining_since IS NOT NULL
          AND candidate.inserted_at >= COALESCE(epoch.activated_at, epoch.created_at) - INTERVAL '300 seconds'
          AND candidate.inserted_at <= epoch.draining_since + ($2 * INTERVAL '1 second')
      )
    ORDER BY candidate.inserted_at ASC, candidate.ctid ASC
    LIMIT $3
  ),
  deleted AS (
    DELETE FROM platform.edge_delivery_slots AS target
    WHERE target.ctid IN (
      SELECT candidate.ctid
      FROM candidates AS candidate
      WHERE NOT EXISTS (
        SELECT 1
        FROM platform.edge_sweep_batch_slots AS batch
        WHERE batch.network_scope_id = candidate.network_scope_id
          AND batch.event_id = candidate.event_id
      )
    )
    RETURNING 1
  ),
  last_candidate AS (
    SELECT candidate.inserted_at, candidate.ctid::text AS ctid
    FROM candidates AS candidate
    ORDER BY candidate.inserted_at DESC, candidate.ctid DESC
    LIMIT 1
  )
  SELECT
    (SELECT count(*) FROM candidates) AS scanned,
    (SELECT count(*) FROM deleted) AS deleted,
    (SELECT inserted_at FROM last_candidate) AS cursor_ts,
    (SELECT ctid FROM last_candidate) AS cursor_ctid
  """

  @delete_delivery_slots_from_cursor_sql """
  WITH candidates AS MATERIALIZED (
    SELECT candidate.ctid, candidate.inserted_at, candidate.network_scope_id, candidate.event_id
    FROM platform.edge_delivery_slots AS candidate
    WHERE candidate.inserted_at < $1
      AND candidate.inserted_at >= $4
      AND (candidate.inserted_at > $4 OR candidate.ctid > $5::tid)
      AND NOT EXISTS (
        SELECT 1
        FROM platform.edge_contract_registry_epochs AS epoch
        WHERE epoch.state = 'draining'
          AND epoch.draining_since IS NOT NULL
          AND candidate.inserted_at >= COALESCE(epoch.activated_at, epoch.created_at) - INTERVAL '300 seconds'
          AND candidate.inserted_at <= epoch.draining_since + ($2 * INTERVAL '1 second')
      )
    ORDER BY candidate.inserted_at ASC, candidate.ctid ASC
    LIMIT $3
  ),
  deleted AS (
    DELETE FROM platform.edge_delivery_slots AS target
    WHERE target.ctid IN (
      SELECT candidate.ctid
      FROM candidates AS candidate
      WHERE NOT EXISTS (
        SELECT 1
        FROM platform.edge_sweep_batch_slots AS batch
        WHERE batch.network_scope_id = candidate.network_scope_id
          AND batch.event_id = candidate.event_id
      )
    )
    RETURNING 1
  ),
  last_candidate AS (
    SELECT candidate.inserted_at, candidate.ctid::text AS ctid
    FROM candidates AS candidate
    ORDER BY candidate.inserted_at DESC, candidate.ctid DESC
    LIMIT 1
  )
  SELECT
    (SELECT count(*) FROM candidates) AS scanned,
    (SELECT count(*) FROM deleted) AS deleted,
    (SELECT inserted_at FROM last_candidate) AS cursor_ts,
    (SELECT ctid FROM last_candidate) AS cursor_ctid
  """

  @delete_event_ledger_sql """
  WITH candidates AS MATERIALIZED (
    SELECT candidate.ctid, candidate.inserted_at, candidate.network_scope_id, candidate.event_id
    FROM platform.event_ledger AS candidate
    WHERE candidate.inserted_at < $1
      AND NOT EXISTS (
        SELECT 1
        FROM platform.edge_contract_registry_epochs AS epoch
        WHERE epoch.state = 'draining'
          AND epoch.draining_since IS NOT NULL
          AND candidate.inserted_at >= COALESCE(epoch.activated_at, epoch.created_at) - INTERVAL '300 seconds'
          AND candidate.inserted_at <= epoch.draining_since + ($2 * INTERVAL '1 second')
      )
    ORDER BY candidate.inserted_at ASC, candidate.ctid ASC
    LIMIT $3
  ),
  deleted AS (
    DELETE FROM platform.event_ledger AS target
    WHERE target.ctid IN (
      SELECT candidate.ctid
      FROM candidates AS candidate
      WHERE NOT EXISTS (
        SELECT 1
        FROM platform.edge_sweep_batch_slots AS batch
        WHERE batch.network_scope_id = candidate.network_scope_id
          AND batch.event_id = candidate.event_id
      )
      AND NOT EXISTS (
        SELECT 1
        FROM platform.edge_delivery_slots AS slot
        WHERE slot.network_scope_id = candidate.network_scope_id
          AND slot.event_id = candidate.event_id
      )
    )
    RETURNING 1
  ),
  advanced AS (
    INSERT INTO platform.edge_ledger_coverage (id, complete_since, updated_at)
    SELECT 1, $1::timestamp AT TIME ZONE 'UTC', now()
    WHERE EXISTS (SELECT 1 FROM deleted)
    ON CONFLICT (id) DO UPDATE
      SET complete_since =
            GREATEST(platform.edge_ledger_coverage.complete_since, EXCLUDED.complete_since),
          updated_at = EXCLUDED.updated_at
  ),
  last_candidate AS (
    SELECT candidate.inserted_at, candidate.ctid::text AS ctid
    FROM candidates AS candidate
    ORDER BY candidate.inserted_at DESC, candidate.ctid DESC
    LIMIT 1
  )
  SELECT
    (SELECT count(*) FROM candidates) AS scanned,
    (SELECT count(*) FROM deleted) AS deleted,
    (SELECT inserted_at FROM last_candidate) AS cursor_ts,
    (SELECT ctid FROM last_candidate) AS cursor_ctid
  """

  @delete_event_ledger_from_cursor_sql """
  WITH candidates AS MATERIALIZED (
    SELECT candidate.ctid, candidate.inserted_at, candidate.network_scope_id, candidate.event_id
    FROM platform.event_ledger AS candidate
    WHERE candidate.inserted_at < $1
      AND candidate.inserted_at >= $4
      AND (candidate.inserted_at > $4 OR candidate.ctid > $5::tid)
      AND NOT EXISTS (
        SELECT 1
        FROM platform.edge_contract_registry_epochs AS epoch
        WHERE epoch.state = 'draining'
          AND epoch.draining_since IS NOT NULL
          AND candidate.inserted_at >= COALESCE(epoch.activated_at, epoch.created_at) - INTERVAL '300 seconds'
          AND candidate.inserted_at <= epoch.draining_since + ($2 * INTERVAL '1 second')
      )
    ORDER BY candidate.inserted_at ASC, candidate.ctid ASC
    LIMIT $3
  ),
  deleted AS (
    DELETE FROM platform.event_ledger AS target
    WHERE target.ctid IN (
      SELECT candidate.ctid
      FROM candidates AS candidate
      WHERE NOT EXISTS (
        SELECT 1
        FROM platform.edge_sweep_batch_slots AS batch
        WHERE batch.network_scope_id = candidate.network_scope_id
          AND batch.event_id = candidate.event_id
      )
      AND NOT EXISTS (
        SELECT 1
        FROM platform.edge_delivery_slots AS slot
        WHERE slot.network_scope_id = candidate.network_scope_id
          AND slot.event_id = candidate.event_id
      )
    )
    RETURNING 1
  ),
  advanced AS (
    INSERT INTO platform.edge_ledger_coverage (id, complete_since, updated_at)
    SELECT 1, $1::timestamp AT TIME ZONE 'UTC', now()
    WHERE EXISTS (SELECT 1 FROM deleted)
    ON CONFLICT (id) DO UPDATE
      SET complete_since =
            GREATEST(platform.edge_ledger_coverage.complete_since, EXCLUDED.complete_since),
          updated_at = EXCLUDED.updated_at
  ),
  last_candidate AS (
    SELECT candidate.inserted_at, candidate.ctid::text AS ctid
    FROM candidates AS candidate
    ORDER BY candidate.inserted_at DESC, candidate.ctid DESC
    LIMIT 1
  )
  SELECT
    (SELECT count(*) FROM candidates) AS scanned,
    (SELECT count(*) FROM deleted) AS deleted,
    (SELECT inserted_at FROM last_candidate) AS cursor_ts,
    (SELECT ctid FROM last_candidate) AS cursor_ctid
  """

  @delete_authority_history_sql """
  DELETE FROM platform.edge_authority_history AS target
  WHERE target.ctid IN (
    SELECT candidate.ctid
    FROM platform.edge_authority_history AS candidate
    WHERE candidate.active_until < $1
      AND candidate.ended_reason NOT IN ('certificate_revoked', 'revoked_cause_unknown')
    LIMIT $2
  )
  """

  @spec default_batch_size() :: pos_integer()
  def default_batch_size, do: @default_batch_size

  @spec default_max_batches() :: pos_integer()
  def default_max_batches, do: @default_max_batches

  @spec draining_epoch_lease_margin_seconds() :: pos_integer()
  def draining_epoch_lease_margin_seconds, do: @draining_epoch_lease_margin_seconds

  @spec retention_components(pos_integer(), pos_integer()) :: %{
          dead_letter_retention_seconds: pos_integer(),
          output_grant_max_lifetime_seconds: pos_integer(),
          spool_retry_horizon_seconds: pos_integer(),
          late_admission_window_seconds: pos_integer()
        }
  def retention_components(
        max_sweep_horizon_seconds \\ PipelineSettings.default_max_horizon_seconds(),
        late_admission_max_age_seconds \\ PipelineSettings.default_late_admission_max_age_seconds()
      )
      when is_integer(max_sweep_horizon_seconds) and max_sweep_horizon_seconds > 0 and
             is_integer(late_admission_max_age_seconds) and late_admission_max_age_seconds > 0 do
    # The source streams have no MaxAge: records leave on acknowledgement, so
    # there is no stream-expiry component. A ledger row must outlive every path
    # that can still need it: the dead-letter redelivery window, the
    # output-grant lifetime, and the agent spool retry horizon.
    dead_letter = EventWriter.Config.edge_record_dead_letter_stream()

    dead_letter_retention_seconds =
      div(
        max(dead_letter.stream_max_age, Map.get(dead_letter, :stream_duplicate_window, 0)),
        @ns_per_second
      )

    output_grant_max_lifetime_seconds = OutputGrants.max_lifetime_seconds()

    spool_retry_horizon_seconds =
      max(
        output_grant_max_lifetime_seconds,
        max_sweep_horizon_seconds + @draining_epoch_lease_margin_seconds
      ) + DeliveryGrants.ttl_seconds()

    %{
      dead_letter_retention_seconds: dead_letter_retention_seconds,
      output_grant_max_lifetime_seconds: output_grant_max_lifetime_seconds,
      spool_retry_horizon_seconds: spool_retry_horizon_seconds,
      late_admission_window_seconds: late_admission_window_seconds(late_admission_max_age_seconds)
    }
  end

  @spec retention_horizon_seconds(pos_integer(), pos_integer()) :: pos_integer()
  def retention_horizon_seconds(
        max_sweep_horizon_seconds \\ PipelineSettings.default_max_horizon_seconds(),
        late_admission_max_age_seconds \\ PipelineSettings.default_late_admission_max_age_seconds()
      ) do
    max_sweep_horizon_seconds
    |> retention_components(late_admission_max_age_seconds)
    |> Map.values()
    |> Enum.max()
  end

  # How long after its production a late record can still matter: the window plus the clock
  # tolerance a producer clock may run ahead of core's.
  defp late_admission_window_seconds(late_admission_max_age_seconds) do
    late_admission_max_age_seconds + div(RecordTrust.clock_tolerance_nano(), @ns_per_second)
  end

  @impl Oban.Worker
  def perform(%Oban.Job{args: args}) do
    config = Application.get_env(:serviceradar_core, __MODULE__, [])

    batch_size =
      resolve_positive_integer(args, "batch_size", config, :batch_size, @default_batch_size)

    max_batches =
      resolve_positive_integer(args, "max_batches", config, :max_batches, @default_max_batches)

    now = DateTime.utc_now()
    margin = @draining_epoch_lease_margin_seconds

    with {:ok, horizon_seconds, late_age_seconds} <- effective_horizon_seconds(),
         cutoff = DateTime.shift(now, second: -horizon_seconds),
         history_cutoff =
           DateTime.shift(now, second: -late_admission_window_seconds(late_age_seconds)),
         {:ok, deleted_batch_slots} <-
           delete_in_batches(
             fn
               limit, nil ->
                 {@delete_sweep_batch_slots_sql, [cutoff, now, margin, limit]}

               limit, {cursor_ts, cursor_ctid} ->
                 {@delete_sweep_batch_slots_from_cursor_sql,
                  [cutoff, now, margin, limit, cursor_ts, cursor_ctid]}
             end,
             batch_size,
             max_batches
           ),
         {:ok, deleted_delivery_slots} <-
           delete_in_batches(
             fn
               limit, nil ->
                 {@delete_delivery_slots_sql, [cutoff, margin, limit]}

               limit, {cursor_ts, cursor_ctid} ->
                 {@delete_delivery_slots_from_cursor_sql,
                  [cutoff, margin, limit, cursor_ts, cursor_ctid]}
             end,
             batch_size,
             max_batches
           ),
         {:ok, deleted_ledger_rows} <-
           delete_in_batches(
             fn
               limit, nil ->
                 {@delete_event_ledger_sql, [cutoff, margin, limit]}

               limit, {cursor_ts, cursor_ctid} ->
                 {@delete_event_ledger_from_cursor_sql,
                  [cutoff, margin, limit, cursor_ts, cursor_ctid]}
             end,
             batch_size,
             max_batches
           ),
         {:ok, deleted_history_intervals} <-
           delete_in_batches(
             fn limit, _cursor -> {@delete_authority_history_sql, [history_cutoff, limit]} end,
             batch_size,
             max_batches
           ) do
      Logger.info(
        "Edge ledger retention completed",
        horizon_seconds: horizon_seconds,
        batch_size: batch_size,
        max_batches: max_batches,
        deleted_sweep_batch_slots: deleted_batch_slots,
        deleted_delivery_slots: deleted_delivery_slots,
        deleted_event_ledger: deleted_ledger_rows,
        deleted_authority_history_intervals: deleted_history_intervals
      )

      :ok
    else
      {:error, reason} ->
        Logger.error("Edge ledger retention failed", reason: inspect(reason))
        {:error, reason}
    end
  end

  defp effective_horizon_seconds do
    default_ceiling = PipelineSettings.default_max_horizon_seconds()

    default_late_age = PipelineSettings.default_late_admission_max_age_seconds()

    case Repo.query(
           """
           SELECT
             max(GREATEST(COALESCE(max_horizon_seconds, 0), COALESCE(horizon_seconds, 0))),
             max(late_admission_max_age_seconds) FILTER (WHERE scope = 'global')
           FROM platform.edge_pipeline_settings
           """,
           []
         ) do
      {:ok, %{rows: [[ceiling, late_age]]}} ->
        ceiling = max(default_ceiling, ceiling || 0)
        late_age = late_age || default_late_age

        {:ok, retention_horizon_seconds(ceiling, late_age), late_age}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp resolve_positive_integer(args, arg_key, config, config_key, default) do
    case Map.get(args || %{}, arg_key) do
      value when is_integer(value) and value > 0 ->
        value

      _ ->
        case Keyword.get(config, config_key, default) do
          value when is_integer(value) and value > 0 -> value
          _ -> default
        end
    end
  end

  defp delete_in_batches(query_fun, batch_size, max_batches) do
    delete_batches_loop(query_fun, batch_size, max_batches, 0, nil, 0)
  end

  defp delete_batches_loop(_query_fun, _batch_size, max_batches, batches, _cursor, deleted_acc)
       when batches >= max_batches do
    {:ok, deleted_acc}
  end

  defp delete_batches_loop(query_fun, batch_size, max_batches, batches, cursor, deleted_acc) do
    {sql, params} = query_fun.(batch_size, cursor)

    case Repo.query(sql, params) do
      {:ok, result} ->
        {scanned, deleted, cursor_ts, cursor_ctid} = batch_result(result)
        next_deleted = deleted_acc + deleted

        if scanned < batch_size do
          {:ok, next_deleted}
        else
          case next_cursor(cursor, batch_size, deleted, cursor_ts, cursor_ctid) do
            :stop ->
              {:ok, next_deleted}

            next ->
              delete_batches_loop(
                query_fun,
                batch_size,
                max_batches,
                batches + 1,
                next,
                next_deleted
              )
          end
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp next_cursor(nil, batch_size, batch_size, _cursor_ts, _cursor_ctid), do: nil
  defp next_cursor(_cursor, _batch_size, _deleted, nil, _cursor_ctid), do: :stop
  defp next_cursor(_cursor, _batch_size, _deleted, _cursor_ts, nil), do: :stop

  defp next_cursor(_cursor, _batch_size, _deleted, cursor_ts, cursor_ctid),
    do: {cursor_ts, cursor_ctid}

  # Candidate-bounded statements return scan/delete counts plus the last scanned row cursor;
  # authority history is a plain DELETE.
  defp batch_result(%{
         columns: ["scanned", "deleted", "cursor_ts", "cursor_ctid"],
         rows: [[scanned, deleted, cursor_ts, cursor_ctid]]
       }) do
    {scanned, deleted, cursor_ts, cursor_ctid}
  end

  defp batch_result(%{num_rows: deleted}), do: {deleted, deleted, nil, nil}
end
