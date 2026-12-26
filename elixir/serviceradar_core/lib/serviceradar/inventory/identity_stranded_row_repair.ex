defmodule ServiceRadar.Inventory.IdentityStrandedRowRepair do
  @moduledoc """
  Manual, resumable Oban worker that audits and repairs device-keyed rows
  stranded on merged-away devices (design D8, tasks 8.3 and 8.4).

  This worker is intentionally **not** registered in
  `ServiceRadar.Inventory.IdentityMaintenanceScheduler`. It runs only when an
  operator explicitly enqueues a job or calls `run/1`.

  All job arguments use a single JSON-compatible string-key, string-mode
  interface (`"mode"`, `"confirm_apply"`, `"batch_size"`, `"pause_ms"`,
  `"max_batches_per_job"`, `"cursor"`, `"completed_tables"`).
  Non-string keys are rejected.

  Safety rails:

    * `"mode"` defaults to `"dry_run"`, which performs `SELECT`-only inspection
      and returns a per-table candidate report without mutating any row.
    * `"apply"` requires **both** `"mode" => "apply"` **and** strict boolean
      `"confirm_apply" => true`. Missing, `false`, `nil`, or string `"true"`
      values are refused immediately (`{:discard, :apply_confirmation_required}`
      in `perform/1`, `{:error, :apply_confirmation_required}` in `run/1`).
    * Every run traverses all 24
      `ServiceRadar.Inventory.Identity.StrandedRowInventory.reassignable_entries/0`
      tables in canonical order so `platform.stateful_alert_rule_states` always
      precedes `platform.alerts`.
    * `"batch_size"`, `"pause_ms"`, and `"max_batches_per_job"` are strictly
      bounded. Runs also yield to a continuation before an internal 45-minute
      elapsed-time budget expires (safely under the 1-hour `TimeLimit`).
    * Merge chains resolve through
      `ServiceRadar.Inventory.Identity.MergeChainResolver`. Cycles, depth-cap
      breaches, non-live terminal devices (`:tombstoned` or `:purged`), and
      anchor-blocked `platform.ocsf_agents`, `platform.device_identifiers`, and
      `platform.device_identifier_archive` rows are counted and never
      repointed in either dry-run or apply mode.
    * In `"apply"` mode, every repaired `{from_uid, to_uid}` group runs inside a
      transaction that locks every existing `platform.ocsf_devices` row along
      the resolved chain in ascending UID order with `FOR NO KEY UPDATE` and
      re-resolves `from_uid` under those locks before delegating to the table's
      canonical conflict strategy.
  """

  use Oban.Worker,
    queue: :maintenance,
    max_attempts: 3,
    unique: [period: :infinity, states: [:available, :scheduled, :retryable]]

  alias Ecto.UUID
  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.DeclarativeChecks.DeclarativeCheckEdgeObservation
  alias ServiceRadar.DeclarativeChecks.DeclarativeCheckInstance
  alias ServiceRadar.Inventory.Availability
  alias ServiceRadar.Inventory.Identity.AgentAnchor
  alias ServiceRadar.Inventory.Identity.EndpointInventoryMoves
  alias ServiceRadar.Inventory.Identity.MergeChainResolver
  alias ServiceRadar.Inventory.Identity.Reassignments
  alias ServiceRadar.Inventory.Identity.StrandedRowInventory
  alias ServiceRadar.Repo
  alias ServiceRadar.SweepJobs.ObanSupport

  require Logger

  @default_batch_size 500
  @max_batch_size 2_000
  @default_pause_ms 250
  @max_pause_ms 60_000
  @default_max_batches_per_job 50
  @max_batches_per_job 500
  # Leave 15 minutes of headroom below the 1-hour TimeLimit entry so a run can
  # always flush its continuation cursor before the watchdog stops the job.
  @max_run_duration_ms to_timeout(minute: 45)

  @uuid_regex ~r/\A[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}\z/
  @pg_bigint_min -9_223_372_036_854_775_808
  @pg_bigint_max 9_223_372_036_854_775_807
  @allowed_arg_keys ~w(mode confirm_apply batch_size pause_ms max_batches_per_job cursor completed_tables simulated_live_agent_ids)

  @table_specs %{
    "platform.device_identifiers" => %{
      key_type: :bigint,
      set_clause: "device_id = $2, last_seen = (now() AT TIME ZONE 'utc')"
    },
    "platform.device_identifier_archive" => %{
      key_type: :bigint,
      set_clause: "device_id = $2"
    },
    "platform.device_source_observations" => %{
      key_type: :uuid,
      set_clause: "device_id = $2, updated_at = NOW()"
    },
    "platform.service_checks" => %{
      key_type: :uuid,
      set_clause: "device_uid = $2, updated_at = NOW()"
    },
    "platform.stateful_alert_rule_states" => %{
      key_type: :uuid
    },
    "platform.alerts" => %{
      key_type: :uuid,
      set_clause: "device_uid = $2, updated_at = (now() AT TIME ZONE 'utc')"
    },
    "platform.ocsf_agents" => %{
      key_type: :text
    },
    "platform.device_agent_availability" => %{
      key_type: :uuid,
      unique_col: "agent_id",
      touch_updated_at: true
    },
    "platform.device_availability_evidence" => %{
      key_type: :composite_text
    },
    "platform.device_composite_check_results" => %{
      key_type: :uuid,
      unique_col: "check_id"
    },
    "platform.declarative_check_instances" => %{
      key_type: :uuid
    },
    "platform.declarative_check_edge_observations" => %{
      key_type: :uuid
    },
    "platform.device_alias_states" => %{
      key_type: :uuid
    },
    "platform.discovered_interfaces" => %{
      key_type: :composite_text,
      unique_col: "interface_uid"
    },
    "platform.interface_settings" => %{
      key_type: :uuid,
      unique_col: "interface_uid",
      touch_updated_at: true
    },
    "platform.anomaly_episodes" => %{
      key_type: :text,
      set_clause: "device_uid = $2, updated_at = (now() AT TIME ZONE 'utc')"
    },
    "platform.endpoint_inventory_scans" => %{
      key_type: :uuid
    },
    "platform.endpoint_inventory_artifacts" => %{
      key_type: :uuid
    },
    "platform.endpoint_inventory_packages" => %{
      key_type: :uuid
    },
    "platform.virtualization_guests" => %{
      key_type: :uuid,
      set_clause: "device_uid = $2, updated_at = NOW()"
    },
    "platform.virtualization_hosts" => %{
      key_type: :uuid,
      set_clause: "device_uid = $2, updated_at = NOW()"
    },
    "platform.virtualization_network_interfaces" => %{
      key_type: :uuid,
      set_clause: "device_uid = $2, updated_at = NOW()"
    },
    "platform.virtualization_host_disks" => %{
      key_type: :uuid,
      set_clause: "device_uid = $2, updated_at = NOW()"
    },
    "platform.ansible_awx_host_memberships" => %{
      key_type: :uuid,
      set_clause: "canonical_device_uid = $2, updated_at = NOW()"
    }
  }

  @type mode :: :dry_run | :apply

  @type table_report :: %{
          candidates: non_neg_integer(),
          repaired: non_neg_integer(),
          skipped_non_live_terminal: non_neg_integer(),
          skipped_anchor_blocked: non_neg_integer(),
          skipped_chain_changed: non_neg_integer(),
          cycles: non_neg_integer(),
          depth_exceeded: non_neg_integer(),
          batches: non_neg_integer(),
          complete: boolean()
        }

  @type report :: %{
          mode: mode(),
          status: :completed | :paused,
          tables: %{optional(String.t()) => table_report()},
          cursor: %{optional(String.t()) => term()},
          completed_tables: [String.t()],
          simulated_live_agent_ids: %{optional(String.t()) => [String.t()]},
          total_candidates: non_neg_integer(),
          total_repaired: non_neg_integer(),
          totals: %{
            cycles: non_neg_integer(),
            depth_exceeded: non_neg_integer(),
            skipped_non_live_terminal: non_neg_integer(),
            skipped_anchor_blocked: non_neg_integer(),
            skipped_chain_changed: non_neg_integer()
          }
        }

  @type validated_config :: %{
          mode: mode(),
          confirm_apply: boolean(),
          tables: [StrandedRowInventory.t()],
          batch_size: pos_integer(),
          pause_ms: non_neg_integer(),
          max_batches_per_job: pos_integer(),
          cursor: %{optional(String.t()) => term()},
          completed_tables: [String.t()],
          simulated_live_agent_ids: %{optional(String.t()) => [String.t()]}
        }

  @impl Oban.Worker
  def perform(%Oban.Job{args: args}) do
    case validate_args(args) do
      {:ok, config} ->
        case run_config(config) do
          {:ok, report} ->
            log_report(report)
            maybe_enqueue_continuation(report, config)

          {:error, reason} ->
            {:error, reason}
        end

      {:error, reason} ->
        {:discard, reason}
    end
  end

  @doc """
  Validates and normalizes JSON-compatible job arguments without touching the
  database.
  """
  @spec validate_args(map()) :: {:ok, validated_config()} | {:error, term()}
  def validate_args(args) when is_map(args) do
    with :ok <- validate_arg_keys(args),
         confirm_apply = Map.get(args, "confirm_apply") === true,
         {:ok, mode} <- validate_mode(Map.get(args, "mode"), confirm_apply),
         {:ok, tables} <- load_canonical_tables(),
         {:ok, batch_size} <-
           validate_bounded_int(
             Map.get(args, "batch_size"),
             @default_batch_size,
             1,
             @max_batch_size,
             :invalid_batch_size
           ),
         {:ok, pause_ms} <-
           validate_bounded_int(
             Map.get(args, "pause_ms"),
             @default_pause_ms,
             0,
             @max_pause_ms,
             :invalid_pause_ms
           ),
         {:ok, max_batches_per_job} <-
           validate_bounded_int(
             Map.get(args, "max_batches_per_job"),
             @default_max_batches_per_job,
             1,
             @max_batches_per_job,
             :invalid_max_batches_per_job
           ),
         {:ok, completed_tables} <-
           validate_completed_tables(Map.get(args, "completed_tables"), tables),
         {:ok, cursor} <-
           validate_cursor(Map.get(args, "cursor"), tables, completed_tables),
         {:ok, simulated_live_agent_ids} <-
           validate_simulated_live_agent_ids(
             Map.get(args, "simulated_live_agent_ids"),
             mode,
             tables,
             completed_tables
           ) do
      {:ok,
       %{
         mode: mode,
         confirm_apply: confirm_apply,
         tables: tables,
         batch_size: batch_size,
         pause_ms: pause_ms,
         max_batches_per_job: max_batches_per_job,
         cursor: cursor,
         completed_tables: completed_tables,
         simulated_live_agent_ids: simulated_live_agent_ids
       }}
    end
  end

  def validate_args(other), do: {:error, {:invalid_args, other}}

  @doc """
  Runs one bounded dry-run or confirmed apply pass synchronously and returns
  the structured per-table report.
  """
  @spec run(map()) :: {:ok, report()} | {:error, term()}
  def run(args \\ %{}) do
    with {:ok, config} <- validate_args(args) do
      run_config(config)
    end
  end

  @doc """
  Returns whether starting work or sleeping `next_pause_ms` would reach or
  exceed `deadline_ms`.
  """
  @spec time_budget_exhausted?(integer(), integer(), non_neg_integer()) :: boolean()
  def time_budget_exhausted?(deadline_ms, now_ms, next_pause_ms \\ 0) do
    now_ms + next_pause_ms >= deadline_ms
  end

  @doc """
  Returns the continuation `schedule_in` delay in seconds preserving `pause_ms`
  across job boundaries.
  """
  @spec continuation_schedule_in_seconds(non_neg_integer()) :: non_neg_integer()
  def continuation_schedule_in_seconds(pause_ms) when is_integer(pause_ms) and pause_ms > 0 do
    div(pause_ms + 999, 1_000)
  end

  def continuation_schedule_in_seconds(_pause_ms), do: 0

  @doc """
  Computes the next cursor map after a batch finishes. A mid-batch
  `:budget_exhausted` outcome keeps the previous cursor unchanged so the
  continuation resumes idempotently without skipping unprocessed rows.
  """
  @spec next_cursor_after_batch(
          map(),
          String.t(),
          list(),
          :table_done | :continue | :budget_exhausted
        ) ::
          map()
  def next_cursor_after_batch(cursor, _table, _rows, :budget_exhausted), do: cursor
  def next_cursor_after_batch(cursor, table, _rows, :table_done), do: Map.delete(cursor, table)

  def next_cursor_after_batch(cursor, table, rows, :continue) do
    {last_key, _uid, _meta} = List.last(rows)
    Map.put(cursor, table, last_key)
  end

  @doc """
  Executes classified repair groups sequentially while checking
  `budget_exhausted_fn.()` before each group. On mid-batch exhaustion, returns
  `{:budget_exhausted, partial_stats}` counting only groups executed so far.
  """
  @spec reduce_batch_groups(
          boolean(),
          list(),
          (-> boolean()),
          (tuple() -> {:ok, map()} | {:error, term()})
        ) :: {:ok, map()} | {:budget_exhausted, map()} | {:error, term()}
  def reduce_batch_groups(_multi_uid?, [], _budget_exhausted_fn, _run_group_fn) do
    {:ok, empty_batch_stats()}
  end

  def reduce_batch_groups(true, groups, budget_exhausted_fn, run_group_fn) do
    initial = {empty_batch_stats(), MapSet.new(), MapSet.new()}

    groups
    |> Enum.reduce_while({:ok, initial}, fn {_from_uid, _to_uid, _path, keys} = group,
                                            {:ok, {acc, repaired_ids, processed_ids}} ->
      if budget_exhausted_fn.() do
        partial = %{
          acc
          | candidates: MapSet.size(processed_ids),
            repaired: MapSet.size(repaired_ids)
        }

        {:halt, {:budget_exhausted, partial}}
      else
        case run_group_fn.(group) do
          {:ok, outcome} ->
            next_repaired_ids =
              Enum.reduce(Map.get(outcome, :repaired_ids, []), repaired_ids, &MapSet.put(&2, &1))

            next_processed =
              if outcome.candidate_adjustment == 0 do
                Enum.reduce(keys, processed_ids, &MapSet.put(&2, &1))
              else
                processed_ids
              end

            next_acc = %{
              acc
              | candidates: MapSet.size(next_processed),
                repaired: MapSet.size(next_repaired_ids),
                skipped_non_live_terminal:
                  acc.skipped_non_live_terminal + outcome.skipped_non_live_terminal,
                skipped_anchor_blocked:
                  acc.skipped_anchor_blocked + outcome.skipped_anchor_blocked,
                skipped_chain_changed: acc.skipped_chain_changed + outcome.skipped_chain_changed,
                cycles: acc.cycles + outcome.cycles,
                depth_exceeded: acc.depth_exceeded + outcome.depth_exceeded
            }

            {:cont, {:ok, {next_acc, next_repaired_ids, next_processed}}}

          {:error, _} = error ->
            {:halt, error}
        end
      end
    end)
    |> case do
      {:ok, {stats, _repaired_ids, _processed_ids}} -> {:ok, stats}
      {:budget_exhausted, partial_stats} -> {:budget_exhausted, partial_stats}
      {:error, _} = error -> error
    end
  end

  def reduce_batch_groups(false, groups, budget_exhausted_fn, run_group_fn) do
    Enum.reduce_while(groups, {:ok, empty_batch_stats()}, fn {_from_uid, _to_uid, _path, keys} =
                                                               group,
                                                             {:ok, acc} ->
      if budget_exhausted_fn.() do
        {:halt, {:budget_exhausted, acc}}
      else
        case run_group_fn.(group) do
          {:ok, outcome} ->
            group_candidates = max(length(keys) - outcome.candidate_adjustment, 0)

            next_acc = %{
              acc
              | candidates: acc.candidates + group_candidates,
                repaired: acc.repaired + outcome.repaired,
                skipped_non_live_terminal:
                  acc.skipped_non_live_terminal + outcome.skipped_non_live_terminal,
                skipped_anchor_blocked:
                  acc.skipped_anchor_blocked + outcome.skipped_anchor_blocked,
                skipped_chain_changed: acc.skipped_chain_changed + outcome.skipped_chain_changed,
                cycles: acc.cycles + outcome.cycles,
                depth_exceeded: acc.depth_exceeded + outcome.depth_exceeded
            }

            {:cont, {:ok, next_acc}}

          {:error, _} = error ->
            {:halt, error}
        end
      end
    end)
  end

  defp run_config(config) do
    started_at = System.monotonic_time(:millisecond)
    deadline_ms = started_at + @max_run_duration_ms
    actor = SystemActor.system(:identity_stranded_row_repair)
    completed_set = MapSet.new(config.completed_tables)

    state = %{
      tables: init_table_reports(config.tables, completed_set),
      cursor: config.cursor,
      completed_tables: config.completed_tables,
      batches_used: 0,
      deadline_ms: deadline_ms,
      simulated_live_agent_ids: config.simulated_live_agent_ids,
      status: :completed
    }

    pending_tables = Enum.reject(config.tables, &MapSet.member?(completed_set, &1.table))

    case process_tables(pending_tables, config, actor, state) do
      {:ok, final_state} ->
        report = build_report(config.mode, final_state)
        duration_ms = System.monotonic_time(:millisecond) - started_at

        :telemetry.execute(
          [:serviceradar, :identity_stranded_row_repair, :run],
          %{
            total_candidates: report.total_candidates,
            total_repaired: report.total_repaired,
            cycles: report.totals.cycles,
            depth_exceeded: report.totals.depth_exceeded,
            skipped_non_live_terminal: report.totals.skipped_non_live_terminal,
            skipped_anchor_blocked: report.totals.skipped_anchor_blocked,
            skipped_chain_changed: report.totals.skipped_chain_changed,
            batches: final_state.batches_used,
            duration_ms: duration_ms
          },
          %{
            mode: report.mode,
            status: report.status,
            cursor: report.cursor,
            completed_tables: report.completed_tables,
            tables: report.tables
          }
        )

        {:ok, report}

      {:error, _} = error ->
        error
    end
  end

  defp process_tables([], _config, _actor, state), do: {:ok, state}

  defp process_tables(
         [_entry | _rest],
         %{max_batches_per_job: max},
         _actor,
         %{batches_used: used} = state
       )
       when used >= max do
    {:ok, %{state | status: :paused}}
  end

  defp process_tables([entry | rest], config, actor, state) do
    if time_budget_exhausted?(state.deadline_ms, System.monotonic_time(:millisecond)) do
      {:ok, %{state | status: :paused}}
    else
      case process_table(entry, rest != [], config, actor, state) do
        {:ok, :table_done, next_state} ->
          process_tables(rest, config, actor, next_state)

        {:ok, :paused, next_state} ->
          {:ok, %{next_state | status: :paused}}

        {:error, _} = error ->
          error
      end
    end
  end

  defp process_table(
         _entry,
         _has_more_tables,
         %{max_batches_per_job: max},
         _actor,
         %{batches_used: used} = state
       )
       when used >= max do
    {:ok, :paused, state}
  end

  defp process_table(entry, has_more_tables, config, actor, state) do
    if time_budget_exhausted?(state.deadline_ms, System.monotonic_time(:millisecond)) do
      {:ok, :paused, state}
    else
      do_process_table(entry, has_more_tables, config, actor, state)
    end
  end

  defp do_process_table(entry, has_more_tables, config, actor, state) do
    spec = Map.fetch!(@table_specs, entry.table)
    cursor_value = Map.get(state.cursor, entry.table)
    batch_started_at = System.monotonic_time(:millisecond)

    with {:ok, rows} <- fetch_candidate_batch(entry, spec, cursor_value, config.batch_size),
         {:ok, resolution_map} <- resolve_batch_uids(rows),
         {:ok, batch_outcome, batch_stats, next_sim_agents} <-
           process_batch(
             entry,
             spec,
             rows,
             resolution_map,
             config.mode,
             actor,
             state.deadline_ms,
             state.simulated_live_agent_ids
           ) do
      batch_duration_ms = System.monotonic_time(:millisecond) - batch_started_at

      table_done? = batch_outcome != :budget_exhausted and length(rows) < config.batch_size

      cursor_outcome =
        cond do
          batch_outcome == :budget_exhausted -> :budget_exhausted
          table_done? -> :table_done
          true -> :continue
        end

      :telemetry.execute(
        [:serviceradar, :identity_stranded_row_repair, :batch],
        %{
          candidate_rows: batch_stats.candidates,
          repaired_rows: batch_stats.repaired,
          cycles: batch_stats.cycles,
          depth_exceeded: batch_stats.depth_exceeded,
          skipped_non_live_terminal: batch_stats.skipped_non_live_terminal,
          skipped_anchor_blocked: batch_stats.skipped_anchor_blocked,
          skipped_chain_changed: batch_stats.skipped_chain_changed,
          duration_ms: batch_duration_ms
        },
        %{table: entry.table, mode: config.mode, completed: table_done?}
      )

      cleared_sim_agents =
        if table_done? and entry.table == "platform.device_identifiers" do
          %{}
        else
          next_sim_agents
        end

      next_state =
        state
        |> Map.put(:simulated_live_agent_ids, cleared_sim_agents)
        |> update_state_after_batch(entry.table, rows, batch_stats, table_done?, cursor_outcome)

      budget_exhausted? = next_state.batches_used >= config.max_batches_per_job
      more_work? = not table_done? or has_more_tables
      now_ms = System.monotonic_time(:millisecond)

      cond do
        batch_outcome == :budget_exhausted ->
          {:ok, :paused, next_state}

        table_done? ->
          handle_table_done(
            has_more_tables,
            budget_exhausted?,
            config.pause_ms,
            now_ms,
            next_state
          )

        budget_exhausted? ->
          {:ok, :paused, next_state}

        time_budget_exhausted?(next_state.deadline_ms, now_ms, config.pause_ms) ->
          {:ok, :paused, next_state}

        true ->
          maybe_pause(config.pause_ms, more_work?)
          process_table(entry, has_more_tables, config, actor, next_state)
      end
    end
  end

  defp handle_table_done(false, _budget_exhausted?, _pause_ms, _now_ms, next_state) do
    {:ok, :table_done, next_state}
  end

  defp handle_table_done(true, true, _pause_ms, _now_ms, next_state) do
    {:ok, :paused, next_state}
  end

  defp handle_table_done(true, false, pause_ms, now_ms, next_state) do
    if time_budget_exhausted?(next_state.deadline_ms, now_ms, pause_ms) do
      {:ok, :paused, next_state}
    else
      maybe_pause(pause_ms, true)
      {:ok, :table_done, next_state}
    end
  end

  defp update_state_after_batch(state, table, rows, batch_stats, table_done?, cursor_outcome) do
    prev = Map.fetch!(state.tables, table)

    updated = %{
      candidates: prev.candidates + batch_stats.candidates,
      repaired: prev.repaired + batch_stats.repaired,
      skipped_non_live_terminal:
        prev.skipped_non_live_terminal + batch_stats.skipped_non_live_terminal,
      skipped_anchor_blocked: prev.skipped_anchor_blocked + batch_stats.skipped_anchor_blocked,
      skipped_chain_changed: prev.skipped_chain_changed + batch_stats.skipped_chain_changed,
      cycles: prev.cycles + batch_stats.cycles,
      depth_exceeded: prev.depth_exceeded + batch_stats.depth_exceeded,
      batches: prev.batches + 1,
      complete: table_done?
    }

    next_cursor = next_cursor_after_batch(state.cursor, table, rows, cursor_outcome)

    next_completed =
      if table_done? and table not in state.completed_tables do
        state.completed_tables ++ [table]
      else
        state.completed_tables
      end

    %{
      state
      | tables: Map.put(state.tables, table, updated),
        cursor: next_cursor,
        completed_tables: next_completed,
        batches_used: state.batches_used + 1
    }
  end

  defp maybe_pause(pause_ms, true) when pause_ms > 0, do: Process.sleep(pause_ms)
  defp maybe_pause(_pause_ms, _should_pause), do: :ok

  defp fetch_candidate_batch(entry, spec, cursor_value, batch_size) do
    {sql, params} = build_candidate_query(entry, spec, cursor_value, batch_size)

    case Repo.query(sql, params) do
      {:ok, %{rows: rows}} ->
        {:ok, Enum.map(rows, &decode_candidate_row(&1, entry.table, spec.key_type))}

      {:error, _} = error ->
        error
    end
  end

  defp build_candidate_query(
         %{table: "platform.stateful_alert_rule_states"} = entry,
         _spec,
         cursor_value,
         batch_size
       ) do
    {cursor_sql, cursor_params, limit_idx} =
      cursor_clause(entry.keyset_column, :uuid, cursor_value, 1)

    sql = """
    SELECT t.id::text,
           substring(t.group_key FROM '(?:^|\\|)device_id=([^|]+)') AS group_key_uid,
           CASE
             WHEN t.group_values ? 'device_id' THEN t.group_values->>'device_id'
             ELSE NULL
           END AS group_values_uid
    FROM platform.stateful_alert_rule_states AS t
    WHERE (
      (
        substring(t.group_key FROM '(?:^|\\|)device_id=([^|]+)') IS NOT NULL
        AND EXISTS (
          SELECT 1
          FROM platform.merge_audit AS m
          WHERE m.from_device_id = substring(t.group_key FROM '(?:^|\\|)device_id=([^|]+)')
            AND m.reason IS DISTINCT FROM 'unmerge'
        )
      )
      OR (
        t.group_values ? 'device_id'
        AND EXISTS (
          SELECT 1
          FROM platform.merge_audit AS m
          WHERE m.from_device_id = t.group_values->>'device_id'
            AND m.reason IS DISTINCT FROM 'unmerge'
        )
      )
    )
    #{cursor_sql}
    ORDER BY t.id ASC
    LIMIT $#{limit_idx}
    """

    {sql, cursor_params ++ [batch_size]}
  end

  defp build_candidate_query(%{table: table} = entry, _spec, cursor_value, batch_size)
       when table in [
              "platform.declarative_check_instances",
              "platform.declarative_check_edge_observations"
            ] do
    {cursor_sql, cursor_params, limit_idx} =
      cursor_clause(entry.keyset_column, :uuid, cursor_value, 1)

    sql = """
    SELECT t.id::text,
           t.device_uid AS device_uid,
           substring(t.target_key FROM '^device:(.+)$') AS target_key_uid
    FROM #{entry.table} AS t
    WHERE (
      (
        t.device_uid IS NOT NULL
        AND EXISTS (
          SELECT 1
          FROM platform.merge_audit AS m
          WHERE m.from_device_id = t.device_uid
            AND m.reason IS DISTINCT FROM 'unmerge'
        )
      )
      OR (
        substring(t.target_key FROM '^device:(.+)$') IS NOT NULL
        AND EXISTS (
          SELECT 1
          FROM platform.merge_audit AS m
          WHERE m.from_device_id = substring(t.target_key FROM '^device:(.+)$')
            AND m.reason IS DISTINCT FROM 'unmerge'
        )
      )
    )
    #{cursor_sql}
    ORDER BY t.id ASC
    LIMIT $#{limit_idx}
    """

    {sql, cursor_params ++ [batch_size]}
  end

  defp build_candidate_query(entry, spec, cursor_value, batch_size) do
    {select_cols, order_cols} = keyset_select_and_order(entry.keyset_column, spec.key_type)

    {cursor_sql, cursor_params, limit_idx} =
      cursor_clause(entry.keyset_column, spec.key_type, cursor_value, 1)

    {extra_where, extra_params, limit_idx} =
      if entry.table == "platform.device_alias_states" do
        states = Enum.map(Reassignments.active_alias_states(), &Atom.to_string/1)
        {"AND t.state = ANY($#{limit_idx}::text[])", [states], limit_idx + 1}
      else
        {"", [], limit_idx}
      end

    dcol = device_col(entry)

    extra_select =
      if identifier_table?(entry.table) do
        ", t.identifier_type, t.identifier_value"
      else
        ""
      end

    sql = """
    SELECT #{select_cols}, t.#{dcol}#{extra_select}
    FROM #{entry.table} AS t
    WHERE t.#{dcol} IS NOT NULL
      AND EXISTS (
        SELECT 1
        FROM platform.merge_audit AS m
        WHERE m.from_device_id = t.#{dcol}
          AND m.reason IS DISTINCT FROM 'unmerge'
      )
      #{extra_where}
      #{cursor_sql}
    ORDER BY #{order_cols}
    LIMIT $#{limit_idx}
    """

    {sql, cursor_params ++ extra_params ++ [batch_size]}
  end

  defp keyset_select_and_order(col, :uuid) when is_binary(col),
    do: {"t.#{col}::text", "t.#{col} ASC"}

  defp keyset_select_and_order(col, _type) when is_binary(col), do: {"t.#{col}", "t.#{col} ASC"}

  defp keyset_select_and_order(cols, :composite_text) when is_list(cols) do
    select = Enum.map_join(cols, ", ", &"t.#{&1}")
    order = Enum.map_join(cols, ", ", &"t.#{&1} ASC")
    {select, order}
  end

  defp cursor_clause(_kcol, _type, nil, next_idx), do: {"", [], next_idx}

  defp cursor_clause(col, :bigint, value, next_idx) when is_binary(col) do
    {"AND t.#{col} > $#{next_idx}::bigint", [value], next_idx + 1}
  end

  defp cursor_clause(col, :uuid, value, next_idx) when is_binary(col) do
    {"AND t.#{col} > $#{next_idx}::text::uuid", [value], next_idx + 1}
  end

  defp cursor_clause(col, :text, value, next_idx) when is_binary(col) do
    {"AND t.#{col} > $#{next_idx}::text", [value], next_idx + 1}
  end

  defp cursor_clause(cols, :composite_text, values, next_idx)
       when is_list(cols) and is_list(values) do
    col_tuple = Enum.map_join(cols, ", ", &"t.#{&1}")

    placeholders =
      values
      |> Enum.with_index(next_idx)
      |> Enum.map_join(", ", fn {_val, idx} -> "$#{idx}::text" end)

    {"AND (#{col_tuple}) > (#{placeholders})", values, next_idx + length(values)}
  end

  defp device_col(%StrandedRowInventory{device_columns: [col]}), do: col

  defp device_col(%StrandedRowInventory{
         table: table,
         device_columns: ["device_uid", "target_key"]
       })
       when table in [
              "platform.declarative_check_instances",
              "platform.declarative_check_edge_observations"
            ] do
    "device_uid"
  end

  defp decode_candidate_row([key, uid_a, uid_b], table, :uuid)
       when table in [
              "platform.stateful_alert_rule_states",
              "platform.declarative_check_instances",
              "platform.declarative_check_edge_observations"
            ] do
    candidate_uids =
      [uid_a, uid_b]
      |> Enum.reject(&(is_nil(&1) or &1 == ""))
      |> Enum.uniq()

    {key, nil, %{candidate_uids: candidate_uids}}
  end

  defp decode_candidate_row([key, uid, identifier_type, identifier_value], table, :bigint)
       when table in ["platform.device_identifiers", "platform.device_identifier_archive"] do
    {key, uid, %{identifier_type: identifier_type, identifier_value: identifier_value}}
  end

  defp decode_candidate_row([key, uid], _table, type) when type in [:bigint, :uuid, :text] do
    {key, uid, nil}
  end

  defp decode_candidate_row(row, _table, :composite_text) do
    {keys, [uid]} = Enum.split(row, length(row) - 1)
    {keys, uid, nil}
  end

  defp resolve_batch_uids([]), do: {:ok, %{}}

  defp resolve_batch_uids(rows) do
    uids =
      rows
      |> Enum.flat_map(fn
        {_key, _uid, %{candidate_uids: candidate_uids}} -> candidate_uids
        {_key, uid, _meta} -> [uid]
      end)
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()

    case uids do
      [] -> {:ok, %{}}
      uids -> MergeChainResolver.resolve_batch(uids)
    end
  end

  defp process_batch(_entry, _spec, [], _resolution_map, _mode, _actor, _deadline_ms, sim_agents) do
    {:ok, :done, empty_batch_stats(), sim_agents}
  end

  defp process_batch(entry, spec, rows, resolution_map, mode, actor, deadline_ms, sim_agents) do
    {skip_stats, candidate_stats, repairable_groups, next_sim_agents} =
      classify_batch(entry, rows, resolution_map, mode, actor, sim_agents)

    case mode do
      :dry_run ->
        {:ok, :done, merge_batch_stats(skip_stats, candidate_stats), next_sim_agents}

      :apply ->
        budget_fn = fn ->
          time_budget_exhausted?(deadline_ms, System.monotonic_time(:millisecond))
        end

        run_group_fn = fn {from_uid, to_uid, path, keys} ->
          apply_group(entry, spec, from_uid, to_uid, path, keys, actor)
        end

        case reduce_batch_groups(
               multi_uid_table?(entry.table),
               repairable_groups,
               budget_fn,
               run_group_fn
             ) do
          {:ok, executed_stats} ->
            {:ok, :done, merge_batch_stats(skip_stats, executed_stats), next_sim_agents}

          {:budget_exhausted, partial_stats} ->
            {:ok, :budget_exhausted, partial_stats, next_sim_agents}

          {:error, _} = error ->
            error
        end
    end
  end

  defp classify_batch(%{table: table} = entry, rows, resolution_map, mode, actor, sim_agents)
       when table in [
              "platform.stateful_alert_rule_states",
              "platform.declarative_check_instances",
              "platform.declarative_check_edge_observations"
            ] do
    initial_sets = %{
      candidates: MapSet.new(),
      cycles: MapSet.new(),
      depth_exceeded: MapSet.new(),
      skipped_non_live_terminal: MapSet.new()
    }

    {sets, grouped} =
      Enum.reduce(rows, {initial_sets, %{}}, fn {key, _uid, %{candidate_uids: candidate_uids}},
                                                {acc_sets, acc_groups} ->
        Enum.reduce(candidate_uids, {acc_sets, acc_groups}, fn candidate_uid, {s_acc, g_acc} ->
          classify_multi_uid_row(
            entry,
            key,
            candidate_uid,
            resolution_map,
            s_acc,
            g_acc,
            mode,
            actor
          )
        end)
      end)

    skip_stats = %{
      empty_batch_stats()
      | cycles: MapSet.size(sets.cycles),
        depth_exceeded: MapSet.size(sets.depth_exceeded),
        skipped_non_live_terminal: MapSet.size(sets.skipped_non_live_terminal)
    }

    candidate_stats = %{empty_batch_stats() | candidates: MapSet.size(sets.candidates)}

    ordered_groups =
      grouped
      |> Enum.sort_by(fn {pair, _entry} -> pair end)
      |> Enum.map(fn {{from_uid, to_uid}, {path, rev_items}} ->
        {from_uid, to_uid, path, Enum.reverse(rev_items)}
      end)

    {skip_stats, candidate_stats, ordered_groups, sim_agents}
  end

  defp classify_batch(entry, rows, resolution_map, mode, actor, sim_agents) do
    initial = {empty_batch_stats(), empty_batch_stats(), %{}, [], sim_agents}

    {skip_stats, candidate_stats, grouped, rev_seq_groups, next_sim_agents} =
      Enum.reduce(rows, initial, fn {key, from_uid, meta},
                                    {skips, cands, groups, seq_acc, sim_acc} ->
        classify_row(
          entry,
          key,
          from_uid,
          meta,
          resolution_map,
          mode,
          actor,
          skips,
          cands,
          groups,
          seq_acc,
          sim_acc
        )
      end)

    grouped_list =
      grouped
      |> Enum.sort_by(fn {pair, _entry} -> pair end)
      |> Enum.map(fn {{from_uid, to_uid}, {path, rev_items}} ->
        {from_uid, to_uid, path, Enum.reverse(rev_items)}
      end)

    ordered_groups = grouped_list ++ Enum.reverse(rev_seq_groups)
    {skip_stats, candidate_stats, ordered_groups, next_sim_agents}
  end

  defp classify_multi_uid_row(
         _entry,
         key,
         candidate_uid,
         resolution_map,
         sets,
         groups,
         _mode,
         _actor
       ) do
    case Map.get(resolution_map, candidate_uid, :unchanged) do
      :unchanged ->
        {sets, groups}

      {:error, {:cycle_detected, _path}} ->
        {%{sets | cycles: MapSet.put(sets.cycles, key)}, groups}

      {:error, {:max_depth_exceeded, _path}} ->
        {%{sets | depth_exceeded: MapSet.put(sets.depth_exceeded, key)}, groups}

      {:ok, _to_uid, %{status: status}} when status != :live ->
        {%{sets | skipped_non_live_terminal: MapSet.put(sets.skipped_non_live_terminal, key)},
         groups}

      {:ok, to_uid, %{status: :live}} when to_uid == candidate_uid ->
        {sets, groups}

      {:ok, to_uid, %{status: :live, path: path}} ->
        next_sets = %{sets | candidates: MapSet.put(sets.candidates, key)}

        next_groups =
          Map.update(groups, {candidate_uid, to_uid}, {path, [key]}, fn {existing_path, items} ->
            {existing_path, [key | items]}
          end)

        {next_sets, next_groups}
    end
  end

  defp classify_row(
         entry,
         key,
         from_uid,
         meta,
         resolution_map,
         mode,
         actor,
         skips,
         cands,
         groups,
         seq_groups,
         sim_agents
       ) do
    case Map.get(resolution_map, from_uid, :unchanged) do
      :unchanged ->
        {skips, cands, groups, seq_groups, sim_agents}

      {:error, {:cycle_detected, _path}} ->
        {%{skips | cycles: skips.cycles + 1}, cands, groups, seq_groups, sim_agents}

      {:error, {:max_depth_exceeded, _path}} ->
        {%{skips | depth_exceeded: skips.depth_exceeded + 1}, cands, groups, seq_groups,
         sim_agents}

      {:ok, _to_uid, %{status: status}} when status != :live ->
        {%{skips | skipped_non_live_terminal: skips.skipped_non_live_terminal + 1}, cands, groups,
         seq_groups, sim_agents}

      {:ok, to_uid, %{status: :live}} when to_uid == from_uid ->
        {skips, cands, groups, seq_groups, sim_agents}

      {:ok, to_uid, %{status: :live, path: path}} ->
        maybe_classify_live_row(
          entry,
          key,
          from_uid,
          to_uid,
          path,
          meta,
          mode,
          actor,
          skips,
          cands,
          groups,
          seq_groups,
          sim_agents
        )
    end
  end

  defp maybe_classify_live_row(
         %{table: "platform.device_identifiers"},
         key,
         from_uid,
         to_uid,
         path,
         %{identifier_type: "agent_id", identifier_value: agent_uid} = meta,
         mode,
         actor,
         skips,
         cands,
         groups,
         seq_groups,
         sim_agents
       )
       when is_binary(agent_uid) and agent_uid != "" do
    case mode do
      :dry_run ->
        sim_list = Map.get(sim_agents, to_uid, [])

        if live_agent_id_conflicts?(agent_uid, to_uid, sim_list, actor) do
          {%{skips | skipped_anchor_blocked: skips.skipped_anchor_blocked + 1}, cands, groups,
           seq_groups, sim_agents}
        else
          next_sim = Map.put(sim_agents, to_uid, Enum.sort(Enum.uniq([agent_uid | sim_list])))
          next_cands = %{cands | candidates: cands.candidates + 1}
          seq_entry = {from_uid, to_uid, path, [{key, meta}]}
          {skips, next_cands, groups, [seq_entry | seq_groups], next_sim}
        end

      :apply ->
        next_cands = %{cands | candidates: cands.candidates + 1}
        seq_entry = {from_uid, to_uid, path, [{key, meta}]}
        {skips, next_cands, groups, [seq_entry | seq_groups], sim_agents}
    end
  end

  defp maybe_classify_live_row(
         entry,
         key,
         from_uid,
         to_uid,
         path,
         meta,
         :dry_run,
         actor,
         skips,
         cands,
         groups,
         seq_groups,
         sim_agents
       ) do
    case canonical_anchor_agent_id(entry.table, key, meta) do
      nil ->
        accept_live_row(
          entry,
          key,
          from_uid,
          to_uid,
          path,
          meta,
          skips,
          cands,
          groups,
          seq_groups,
          sim_agents
        )

      agent_uid ->
        if AgentAnchor.conflicts_with_anchor?(agent_uid, to_uid, actor) do
          {%{skips | skipped_anchor_blocked: skips.skipped_anchor_blocked + 1}, cands, groups,
           seq_groups, sim_agents}
        else
          accept_live_row(
            entry,
            key,
            from_uid,
            to_uid,
            path,
            meta,
            skips,
            cands,
            groups,
            seq_groups,
            sim_agents
          )
        end
    end
  end

  defp maybe_classify_live_row(
         entry,
         key,
         from_uid,
         to_uid,
         path,
         meta,
         :apply,
         _actor,
         skips,
         cands,
         groups,
         seq_groups,
         sim_agents
       ) do
    accept_live_row(
      entry,
      key,
      from_uid,
      to_uid,
      path,
      meta,
      skips,
      cands,
      groups,
      seq_groups,
      sim_agents
    )
  end

  defp accept_live_row(
         entry,
         key,
         from_uid,
         to_uid,
         path,
         meta,
         skips,
         cands,
         groups,
         seq_groups,
         sim_agents
       ) do
    item = if identifier_table?(entry.table), do: {key, meta}, else: key
    next_cands = %{cands | candidates: cands.candidates + 1}

    next_groups =
      Map.update(groups, {from_uid, to_uid}, {path, [item]}, fn {existing_path, items} ->
        {existing_path, [item | items]}
      end)

    {skips, next_cands, next_groups, seq_groups, sim_agents}
  end

  defp canonical_anchor_agent_id("platform.ocsf_agents", agent_uid, _meta)
       when is_binary(agent_uid) and agent_uid != "",
       do: agent_uid

  defp canonical_anchor_agent_id("platform.device_identifier_archive", _id, %{
         identifier_type: "agent_id",
         identifier_value: agent_uid
       })
       when is_binary(agent_uid) and agent_uid != "", do: agent_uid

  defp canonical_anchor_agent_id(_table, _key, _meta), do: nil

  defp identifier_table?(table) do
    table in ["platform.device_identifiers", "platform.device_identifier_archive"]
  end

  defp multi_uid_table?(table) do
    table in [
      "platform.stateful_alert_rule_states",
      "platform.declarative_check_instances",
      "platform.declarative_check_edge_observations"
    ]
  end

  defp live_agent_id_conflicts?(agent_uid, to_uid, simulated_live_ids, actor) do
    AgentAnchor.conflicts_with_anchor?(agent_uid, to_uid, actor) or
      (Enum.any?(simulated_live_ids, &(&1 != agent_uid)) and
         Enum.any?(AgentAnchor.anchored_device_uids(agent_uid, actor), &(&1 != to_uid)))
  end

  defp merge_batch_stats(a, b) do
    %{
      candidates: a.candidates + b.candidates,
      repaired: a.repaired + b.repaired,
      skipped_non_live_terminal: a.skipped_non_live_terminal + b.skipped_non_live_terminal,
      skipped_anchor_blocked: a.skipped_anchor_blocked + b.skipped_anchor_blocked,
      skipped_chain_changed: a.skipped_chain_changed + b.skipped_chain_changed,
      cycles: a.cycles + b.cycles,
      depth_exceeded: a.depth_exceeded + b.depth_exceeded
    }
  end

  defp apply_group(entry, spec, from_uid, to_uid, path, keys, actor) do
    Repo.transaction(fn ->
      case lock_chain_and_revalidate(entry.table, from_uid, to_uid, path) do
        {:ok, :valid} ->
          case apply_table_strategy(entry, spec, from_uid, to_uid, keys, actor) do
            {:ok, result} ->
              result
              |> Map.put_new(:skipped_chain_changed, 0)
              |> Map.put_new(:cycles, 0)
              |> Map.put_new(:depth_exceeded, 0)
              |> Map.put_new(:candidate_adjustment, result.skipped_anchor_blocked)

            {:error, reason} ->
              Repo.rollback(reason)
          end

        {:skip, skip_field} ->
          count = length(keys)

          Map.put(
            %{
              repaired: 0,
              skipped_non_live_terminal: 0,
              skipped_anchor_blocked: 0,
              skipped_chain_changed: 0,
              cycles: 0,
              depth_exceeded: 0,
              candidate_adjustment: count
            },
            skip_field,
            count
          )

        {:error, reason} ->
          Repo.rollback(reason)
      end
    end)
  end

  defp lock_chain_and_revalidate(table, from_uid, to_uid, path) do
    chain_uids = Enum.sort(Enum.uniq([from_uid, to_uid | path]))

    sql = """
    SELECT uid
    FROM platform.ocsf_devices
    WHERE uid = ANY($1::text[])
    ORDER BY uid ASC
    FOR NO KEY UPDATE
    """

    with :ok <- maybe_lock_availability_rows(table, chain_uids),
         {:ok, _rows} <- Repo.query(sql, [chain_uids]) do
      resolution = MergeChainResolver.resolve(from_uid)

      case resolution do
        {:ok, ^to_uid, %{status: :live, path: ^path}} ->
          {:ok, :valid}

        {:ok, _other_to, %{status: status}} when status != :live ->
          {:skip, :skipped_non_live_terminal}

        {:error, {:cycle_detected, _}} ->
          {:skip, :cycles}

        {:error, {:max_depth_exceeded, _}} ->
          {:skip, :depth_exceeded}

        {:error, reason} ->
          {:error, reason}

        _unchanged_or_rerouted ->
          {:skip, :skipped_chain_changed}
      end
    end
  end

  # Matches MergeEngine.lock_availability_rows/1 lock order so concurrent sweep
  # ingest and repair never deadlock on availability rows vs device rows.
  defp maybe_lock_availability_rows("platform.device_agent_availability", chain_uids) do
    sql = """
    SELECT id
    FROM platform.device_agent_availability
    WHERE device_uid = ANY($1::text[])
    ORDER BY device_uid, agent_id
    FOR NO KEY UPDATE
    """

    case Repo.query(sql, [chain_uids]) do
      {:ok, _result} -> :ok
      {:error, _} = error -> error
    end
  end

  defp maybe_lock_availability_rows(_table, _chain_uids), do: :ok

  defp apply_table_strategy(%{table: table} = entry, spec, from_uid, to_uid, items, actor)
       when table in ["platform.device_identifiers", "platform.device_identifier_archive"] do
    {agent_items, other_items} =
      Enum.split_with(items, fn {_id, meta} ->
        match?(
          %{identifier_type: "agent_id", identifier_value: val} when is_binary(val) and val != "",
          meta
        )
      end)

    with {:ok, other_count} <-
           update_identifier_ids(
             entry,
             spec,
             from_uid,
             to_uid,
             Enum.map(other_items, &elem(&1, 0))
           ),
         {:ok, agent_count, blocked_count} <-
           apply_agent_identifier_items(entry, spec, from_uid, to_uid, agent_items, actor),
         total_count = other_count + agent_count,
         :ok <- maybe_bump_identity_revisions(total_count, from_uid, to_uid) do
      {:ok,
       %{
         repaired: total_count,
         skipped_non_live_terminal: 0,
         skipped_anchor_blocked: blocked_count
       }}
    end
  end

  defp apply_table_strategy(
         %{conflict_strategy: :direct_update} = entry,
         spec,
         from_uid,
         to_uid,
         keys,
         _actor
       ) do
    {array_expr, key_col} = key_array_filter(entry.keyset_column, spec.key_type, 3)

    sql = """
    UPDATE #{entry.table}
    SET #{spec.set_clause}
    WHERE #{device_col(entry)} = $1
      AND #{key_col} = ANY(#{array_expr})
    """

    case Repo.query(sql, [from_uid, to_uid, keys]) do
      {:ok, %{num_rows: count}} ->
        {:ok, %{repaired: count, skipped_non_live_terminal: 0, skipped_anchor_blocked: 0}}

      {:error, _} = error ->
        error
    end
  end

  defp apply_table_strategy(
         %{conflict_strategy: :endpoint_inventory_move} = entry,
         _spec,
         from_uid,
         to_uid,
         keys,
         _actor
       ) do
    with :ok <- EndpointInventoryMoves.ensure_endpoint_inventory_survivor_ordinal(to_uid),
         {:ok, %{num_rows: count}} <-
           Repo.query(
             """
             UPDATE #{entry.table}
             SET device_uid = $2
             WHERE #{device_col(entry)} = $1
               AND id = ANY($3::text[]::uuid[])
             """,
             [from_uid, to_uid, keys]
           ),
         {:ok, _} <-
           Repo.query(
             "UPDATE platform.device_fleet_ordinals SET tombstoned = TRUE WHERE uid = $1",
             [from_uid]
           ) do
      {:ok, %{repaired: count, skipped_non_live_terminal: 0, skipped_anchor_blocked: 0}}
    end
  end

  defp apply_table_strategy(
         %{table: "platform.discovered_interfaces"},
         _spec,
         from_uid,
         to_uid,
         keys,
         _actor
       ) do
    interface_uids = Enum.map(keys, fn [_dev_id, interface_uid] -> interface_uid end)

    delete_sql = """
    DELETE FROM platform.discovered_interfaces AS src
    WHERE src.device_id = $1
      AND src.interface_uid = ANY($3::text[])
      AND EXISTS (
        SELECT 1
        FROM platform.discovered_interfaces AS dst
        WHERE dst.device_id = $2
          AND dst.interface_uid = src.interface_uid
      )
    """

    update_sql = """
    UPDATE platform.discovered_interfaces
    SET device_id = $2
    WHERE device_id = $1
      AND interface_uid = ANY($3::text[])
    """

    with {:ok, %{num_rows: deleted}} <- Repo.query(delete_sql, [from_uid, to_uid, interface_uids]),
         {:ok, %{num_rows: updated}} <- Repo.query(update_sql, [from_uid, to_uid, interface_uids]) do
      {:ok,
       %{
         repaired: deleted + updated,
         skipped_non_live_terminal: 0,
         skipped_anchor_blocked: 0
       }}
    end
  end

  defp apply_table_strategy(
         %{conflict_strategy: :drop_duplicate_for_survivor} = entry,
         spec,
         from_uid,
         to_uid,
         keys,
         _actor
       ) do
    dcol = device_col(entry)
    ucol = spec.unique_col

    set_clause =
      if Map.get(spec, :touch_updated_at, false) do
        "#{dcol} = $2, updated_at = (now() AT TIME ZONE 'utc')"
      else
        "#{dcol} = $2"
      end

    delete_sql = """
    DELETE FROM #{entry.table} AS src
    WHERE src.#{dcol} = $1
      AND src.id = ANY($3::text[]::uuid[])
      AND EXISTS (
        SELECT 1
        FROM #{entry.table} AS dst
        WHERE dst.#{dcol} = $2
          AND dst.#{ucol} = src.#{ucol}
      )
    """

    update_sql = """
    UPDATE #{entry.table}
    SET #{set_clause}
    WHERE #{dcol} = $1
      AND id = ANY($3::text[]::uuid[])
    """

    with {:ok, %{num_rows: deleted}} <- Repo.query(delete_sql, [from_uid, to_uid, keys]),
         {:ok, %{num_rows: updated}} <- Repo.query(update_sql, [from_uid, to_uid, keys]) do
      {:ok,
       %{
         repaired: deleted + updated,
         skipped_non_live_terminal: 0,
         skipped_anchor_blocked: 0
       }}
    end
  end

  defp apply_table_strategy(
         %{conflict_strategy: :newest_wins_upsert},
         _spec,
         from_uid,
         to_uid,
         keys,
         _actor
       ) do
    evidence_keys = Enum.map(keys, fn [_dev, kind, inst, rep] -> {kind, inst, rep} end)

    case Availability.move_evidence_for_keys(from_uid, to_uid, evidence_keys) do
      {:ok, consumed_count} ->
        {:ok,
         %{
           repaired: consumed_count,
           skipped_non_live_terminal: 0,
           skipped_anchor_blocked: 0
         }}

      {:error, _} = error ->
        error
    end
  end

  defp apply_table_strategy(
         %{conflict_strategy: :stateful_alert_group_key},
         _spec,
         from_uid,
         to_uid,
         keys,
         _actor
       ) do
    case Reassignments.reassign_stateful_alert_rule_states_with_ids(from_uid, to_uid, keys) do
      {:ok, affected_ids} ->
        {:ok,
         %{
           repaired: length(affected_ids),
           repaired_ids: affected_ids,
           skipped_non_live_terminal: 0,
           skipped_anchor_blocked: 0
         }}

      {:error, _} = error ->
        error
    end
  end

  defp apply_table_strategy(
         %{table: "platform.declarative_check_instances"},
         _spec,
         from_uid,
         to_uid,
         keys,
         actor
       ) do
    case DeclarativeCheckInstance.reassign_device_with_ids(from_uid, to_uid,
           actor: actor,
           ids: keys
         ) do
      {:ok, ids} ->
        {:ok,
         %{
           repaired: length(ids),
           repaired_ids: ids,
           skipped_non_live_terminal: 0,
           skipped_anchor_blocked: 0
         }}

      {:error, _} = error ->
        error
    end
  end

  defp apply_table_strategy(
         %{table: "platform.declarative_check_edge_observations"},
         _spec,
         from_uid,
         to_uid,
         keys,
         actor
       ) do
    case DeclarativeCheckEdgeObservation.reassign_device_with_ids(from_uid, to_uid,
           actor: actor,
           ids: keys
         ) do
      {:ok, ids} ->
        {:ok,
         %{
           repaired: length(ids),
           repaired_ids: ids,
           skipped_non_live_terminal: 0,
           skipped_anchor_blocked: 0
         }}

      {:error, _} = error ->
        error
    end
  end

  defp apply_table_strategy(
         %{conflict_strategy: :fold_alias_state},
         _spec,
         from_uid,
         to_uid,
         keys,
         actor
       ) do
    case Reassignments.reassign_alias_states_by_ids(from_uid, to_uid, keys, actor) do
      {:ok, count} ->
        {:ok, %{repaired: count, skipped_non_live_terminal: 0, skipped_anchor_blocked: 0}}

      {:error, _} = error ->
        error
    end
  end

  defp apply_table_strategy(
         %{conflict_strategy: :anchor_guarded_update},
         _spec,
         from_uid,
         to_uid,
         keys,
         actor
       ) do
    case Reassignments.reassign_agents_by_uids(from_uid, to_uid, keys, actor) do
      {:ok, %{moved: moved, blocked: blocked}} ->
        {:ok, %{repaired: moved, skipped_non_live_terminal: 0, skipped_anchor_blocked: blocked}}

      {:error, _} = error ->
        error
    end
  end

  defp update_identifier_ids(_entry, _spec, _from_uid, _to_uid, []), do: {:ok, 0}

  defp update_identifier_ids(entry, spec, from_uid, to_uid, ids) do
    sql = """
    UPDATE #{entry.table}
    SET #{spec.set_clause}
    WHERE #{device_col(entry)} = $1
      AND id = ANY($3::bigint[])
    """

    case Repo.query(sql, [from_uid, to_uid, ids]) do
      {:ok, %{num_rows: count}} -> {:ok, count}
      {:error, _} = error -> error
    end
  end

  defp apply_agent_identifier_items(entry, spec, from_uid, to_uid, agent_items, actor) do
    agent_items
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.reduce_while({:ok, 0, 0}, fn {id, %{identifier_value: agent_uid}},
                                         {:ok, moved, blocked} ->
      if AgentAnchor.conflicts_with_anchor?(agent_uid, to_uid, actor) do
        {:cont, {:ok, moved, blocked + 1}}
      else
        case update_identifier_ids(entry, spec, from_uid, to_uid, [id]) do
          {:ok, count} ->
            {:cont, {:ok, moved + count, blocked}}

          {:error, _} = error ->
            {:halt, error}
        end
      end
    end)
  end

  defp maybe_bump_identity_revisions(0, _from_uid, _to_uid), do: :ok

  defp maybe_bump_identity_revisions(count, from_uid, to_uid) when count > 0 do
    uids = Enum.sort(Enum.uniq([from_uid, to_uid]))

    case Repo.query(
           """
           UPDATE platform.ocsf_devices
           SET identity_revision = identity_revision + 1
           WHERE uid = ANY($1::text[])
           """,
           [uids]
         ) do
      {:ok, _result} -> :ok
      {:error, _} = error -> error
    end
  end

  defp key_array_filter(col, :bigint, idx), do: {"$#{idx}::bigint[]", col}
  defp key_array_filter(col, :uuid, idx), do: {"$#{idx}::text[]::uuid[]", col}
  defp key_array_filter(col, :text, idx), do: {"$#{idx}::text[]", col}

  defp log_report(report) do
    Logger.info(
      "IdentityStrandedRowRepair #{report.mode} #{report.status}: " <>
        "candidates=#{report.total_candidates} repaired=#{report.total_repaired} " <>
        "cycles=#{report.totals.cycles} depth_exceeded=#{report.totals.depth_exceeded} " <>
        "skipped_non_live_terminal=#{report.totals.skipped_non_live_terminal} " <>
        "skipped_anchor_blocked=#{report.totals.skipped_anchor_blocked} " <>
        "skipped_chain_changed=#{report.totals.skipped_chain_changed}",
      mode: report.mode,
      status: report.status,
      total_candidates: report.total_candidates,
      total_repaired: report.total_repaired,
      totals: inspect(report.totals),
      cursor: inspect(report.cursor),
      completed_tables: inspect(report.completed_tables),
      tables: inspect(report.tables)
    )
  end

  defp maybe_enqueue_continuation(%{status: :completed}, _config), do: :ok

  defp maybe_enqueue_continuation(%{status: :paused} = report, config) do
    args =
      %{
        "mode" => Atom.to_string(config.mode),
        "batch_size" => config.batch_size,
        "pause_ms" => config.pause_ms,
        "max_batches_per_job" => config.max_batches_per_job,
        "cursor" => report.cursor,
        "completed_tables" => report.completed_tables
      }
      |> maybe_put_confirm_apply(config.mode, config.confirm_apply)
      |> maybe_put_simulated_live_agent_ids(config.mode, report.simulated_live_agent_ids)

    job_opts =
      case continuation_schedule_in_seconds(config.pause_ms) do
        0 -> []
        seconds -> [schedule_in: seconds]
      end

    args
    |> new(job_opts)
    |> ObanSupport.safe_insert()
    |> case do
      {:ok, _job} -> :ok
      {:error, reason} -> {:error, {:continuation_enqueue_failed, reason}}
    end
  end

  defp maybe_put_confirm_apply(args, :apply, true), do: Map.put(args, "confirm_apply", true)
  defp maybe_put_confirm_apply(args, _mode, _confirm), do: args

  defp maybe_put_simulated_live_agent_ids(args, :dry_run, sim) when map_size(sim) > 0 do
    Map.put(args, "simulated_live_agent_ids", sim)
  end

  defp maybe_put_simulated_live_agent_ids(args, _mode, _sim), do: args

  defp init_table_reports(tables, completed_set) do
    Map.new(tables, fn entry ->
      {entry.table,
       %{
         candidates: 0,
         repaired: 0,
         skipped_non_live_terminal: 0,
         skipped_anchor_blocked: 0,
         skipped_chain_changed: 0,
         cycles: 0,
         depth_exceeded: 0,
         batches: 0,
         complete: MapSet.member?(completed_set, entry.table)
       }}
    end)
  end

  defp build_report(mode, state) do
    {total_candidates, total_repaired, totals} =
      Enum.reduce(
        state.tables,
        {0, 0,
         %{
           cycles: 0,
           depth_exceeded: 0,
           skipped_non_live_terminal: 0,
           skipped_anchor_blocked: 0,
           skipped_chain_changed: 0
         }},
        fn {_table, stats}, {cand, rep, acc_totals} ->
          next_totals = %{
            cycles: acc_totals.cycles + stats.cycles,
            depth_exceeded: acc_totals.depth_exceeded + stats.depth_exceeded,
            skipped_non_live_terminal:
              acc_totals.skipped_non_live_terminal + stats.skipped_non_live_terminal,
            skipped_anchor_blocked:
              acc_totals.skipped_anchor_blocked + stats.skipped_anchor_blocked,
            skipped_chain_changed: acc_totals.skipped_chain_changed + stats.skipped_chain_changed
          }

          {cand + stats.candidates, rep + stats.repaired, next_totals}
        end
      )

    %{
      mode: mode,
      status: state.status,
      tables: state.tables,
      cursor: state.cursor,
      completed_tables: state.completed_tables,
      simulated_live_agent_ids: state.simulated_live_agent_ids,
      total_candidates: total_candidates,
      total_repaired: total_repaired,
      totals: totals
    }
  end

  defp empty_batch_stats do
    %{
      candidates: 0,
      repaired: 0,
      skipped_non_live_terminal: 0,
      skipped_anchor_blocked: 0,
      skipped_chain_changed: 0,
      cycles: 0,
      depth_exceeded: 0
    }
  end

  defp validate_arg_keys(args) do
    case Enum.find(Map.keys(args), &(not is_binary(&1) or &1 not in @allowed_arg_keys)) do
      nil -> :ok
      bad_key -> {:error, {:invalid_arg_key, bad_key}}
    end
  end

  defp validate_mode(nil, _confirm_apply), do: {:ok, :dry_run}
  defp validate_mode("dry_run", _confirm_apply), do: {:ok, :dry_run}
  defp validate_mode("apply", true), do: {:ok, :apply}
  defp validate_mode("apply", false), do: {:error, :apply_confirmation_required}
  defp validate_mode(other, _confirm_apply), do: {:error, {:invalid_mode, other}}

  defp load_canonical_tables do
    entries = StrandedRowInventory.reassignable_entries()
    with :ok <- validate_entry_specs(entries), do: {:ok, entries}
  end

  defp validate_entry_specs(entries) do
    Enum.each(entries, fn entry ->
      _spec = Map.fetch!(@table_specs, entry.table)

      if not multi_uid_table?(entry.table) do
        _col = device_col(entry)
      end
    end)

    :ok
  end

  defp validate_bounded_int(nil, default, _min, _max, _err), do: {:ok, default}

  defp validate_bounded_int(value, _default, min, max, _err)
       when is_integer(value) and value >= min and value <= max do
    {:ok, value}
  end

  defp validate_bounded_int(value, _default, _min, _max, err), do: {:error, {err, value}}

  defp validate_cursor(nil, _tables, _completed_tables), do: {:ok, %{}}

  defp validate_cursor(cursor, _tables, _completed_tables) when cursor == %{}, do: {:ok, %{}}

  defp validate_cursor(cursor, tables, completed_tables) when is_map(cursor) do
    pending = Enum.drop(tables, length(completed_tables))

    case {Map.to_list(cursor), pending} do
      {[{table, value}], [next_entry | _rest]} when is_binary(table) ->
        if table == next_entry.table do
          spec = Map.fetch!(@table_specs, table)

          if valid_cursor_value?(value, next_entry.keyset_column, spec.key_type) do
            {:ok, %{table => value}}
          else
            {:error, {:invalid_cursor_value, table, value}}
          end
        else
          {:error, {:invalid_cursor_table, table}}
        end

      {[{table, value}], _pending} when not is_binary(table) ->
        {:error, {:invalid_cursor, table, value}}

      {[{table, _value}], []} ->
        {:error, {:invalid_cursor_table, table}}

      {entries, _pending} when length(entries) > 1 ->
        {:error, {:invalid_cursor, :multiple_cursor_entries}}
    end
  end

  defp validate_cursor(other, _tables, _completed_tables), do: {:error, {:invalid_cursor, other}}

  defp valid_cursor_value?(value, _col, :bigint) do
    is_integer(value) and value >= @pg_bigint_min and value <= @pg_bigint_max
  end

  defp valid_cursor_value?(value, _col, :text), do: is_binary(value) and value != ""

  defp valid_cursor_value?(value, _col, :uuid) do
    is_binary(value) and byte_size(value) == 36 and Regex.match?(@uuid_regex, value) and
      match?({:ok, _}, UUID.cast(value))
  end

  defp valid_cursor_value?(values, cols, :composite_text) when is_list(cols) do
    is_list(values) and length(values) == length(cols) and Enum.all?(values, &is_binary/1)
  end

  defp valid_cursor_value?(_value, _col, _type), do: false

  defp validate_completed_tables(nil, _canonical_tables), do: {:ok, []}

  defp validate_completed_tables(completed, canonical_tables) when is_list(completed) do
    canonical_names = Enum.map(canonical_tables, & &1.table)
    expected_prefix = Enum.take(canonical_names, length(completed))

    if Enum.all?(completed, &is_binary/1) and length(completed) <= length(canonical_names) and
         completed == expected_prefix do
      {:ok, completed}
    else
      {:error, {:invalid_completed_tables, completed}}
    end
  end

  defp validate_completed_tables(other, _canonical_tables),
    do: {:error, {:invalid_completed_tables, other}}

  defp validate_simulated_live_agent_ids(nil, _mode, _tables, _completed_tables), do: {:ok, %{}}

  defp validate_simulated_live_agent_ids(_value, :apply, _tables, _completed_tables) do
    {:error, :simulated_live_agent_ids_not_allowed_in_apply}
  end

  defp validate_simulated_live_agent_ids(value, :dry_run, _tables, _completed_tables)
       when value == %{} do
    {:ok, %{}}
  end

  defp validate_simulated_live_agent_ids(value, :dry_run, tables, completed_tables)
       when is_map(value) do
    pending = Enum.drop(tables, length(completed_tables))

    with [%StrandedRowInventory{table: "platform.device_identifiers"} | _] <- pending,
         true <- valid_simulated_live_agent_ids_map?(value) do
      {:ok, Map.new(value, fn {dest, ids} -> {dest, Enum.sort(Enum.uniq(ids))} end)}
    else
      _ -> {:error, {:invalid_simulated_live_agent_ids, value}}
    end
  end

  defp validate_simulated_live_agent_ids(other, :dry_run, _tables, _completed_tables) do
    {:error, {:invalid_simulated_live_agent_ids, other}}
  end

  defp valid_simulated_live_agent_ids_map?(map) do
    Enum.all?(map, fn {dest, ids} ->
      is_binary(dest) and dest != "" and is_list(ids) and
        Enum.all?(ids, &(is_binary(&1) and &1 != ""))
    end)
  end
end
