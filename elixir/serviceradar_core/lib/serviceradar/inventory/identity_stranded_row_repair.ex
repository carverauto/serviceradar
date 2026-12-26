defmodule ServiceRadar.Inventory.IdentityStrandedRowRepair do
  @moduledoc """
  Manual, resumable Oban worker that audits and repairs device-keyed rows
  stranded on merged-away devices (design D8, tasks 8.3 and 8.4).

  This worker is intentionally **not** registered in
  `ServiceRadar.Inventory.IdentityMaintenanceScheduler`. It runs only when an
  operator explicitly enqueues a job or calls `run/1`.

  Safety rails:

    * `mode` defaults to `"dry_run"`, which performs `SELECT`-only inspection
      and returns a per-table candidate report without mutating any row.
    * `"apply"` requires **both** `mode: "apply"` **and** strict boolean
      `confirm_apply: true`. Missing, `false`, `nil`, or string `"true"`
      values are refused immediately (`{:discard, :apply_confirmation_required}`
      in `perform/1`, `{:error, :apply_confirmation_required}` in `run/1`).
    * `tables` must be a non-empty subset of
      `ServiceRadar.Inventory.Identity.StrandedRowInventory.reassignable_entries/0`;
      `:leave`, `:cannot_reassign`, and unknown tables are rejected. Selected
      tables always run in canonical order so
      `platform.stateful_alert_rule_states` precedes `platform.alerts`.
    * `batch_size`, `pause_ms`, and `max_batches_per_job` are strictly bounded.
    * Merge chains resolve through
      `ServiceRadar.Inventory.Identity.MergeChainResolver.resolve_batch/2`.
      Cycles, depth-cap breaches, and non-live terminal devices (`:tombstoned`
      or `:purged`) are counted and never repointed.
    * In `"apply"` mode, every repaired `{from_uid, to_uid}` group runs inside a
      transaction that locks existing `platform.ocsf_devices` rows in ascending
      UID order with `FOR NO KEY UPDATE` and re-verifies that `to_uid` is still
      live before delegating to the table's canonical conflict strategy.
  """

  use Oban.Worker,
    queue: :maintenance,
    max_attempts: 3,
    unique: [period: :infinity, states: [:available, :scheduled, :retryable]]

  alias Ecto.UUID
  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.DeclarativeChecks.DeclarativeCheckEdgeObservation
  alias ServiceRadar.DeclarativeChecks.DeclarativeCheckInstance
  alias ServiceRadar.Inventory.Identity.EndpointInventoryMoves
  alias ServiceRadar.Inventory.Identity.MergeChainResolver
  alias ServiceRadar.Inventory.Identity.Reassignments
  alias ServiceRadar.Inventory.Identity.StrandedRowInventory
  alias ServiceRadar.Repo
  alias ServiceRadar.SweepJobs.ObanSupport

  @default_batch_size 500
  @max_batch_size 2_000
  @default_pause_ms 250
  @max_pause_ms 60_000
  @default_max_batches_per_job 50
  @max_batches_per_job 500
  @default_max_depth 16

  @active_alias_states "('detected', 'confirmed', 'updated', 'stale')"

  @table_specs %{
    "platform.device_identifiers" => %{
      key_type: :bigint,
      device_col: "device_id",
      set_clause: "device_id = $2, last_seen = (now() AT TIME ZONE 'utc')"
    },
    "platform.device_identifier_archive" => %{
      key_type: :bigint,
      device_col: "device_id",
      set_clause: "device_id = $2"
    },
    "platform.device_source_observations" => %{
      key_type: :uuid,
      device_col: "device_id",
      set_clause: "device_id = $2"
    },
    "platform.service_checks" => %{
      key_type: :uuid,
      device_col: "device_uid",
      set_clause: "device_uid = $2"
    },
    "platform.stateful_alert_rule_states" => %{
      key_type: :uuid,
      device_col: :stateful_alert_group_key
    },
    "platform.alerts" => %{
      key_type: :uuid,
      device_col: "device_uid",
      set_clause: "device_uid = $2, updated_at = (now() AT TIME ZONE 'utc')"
    },
    "platform.ocsf_agents" => %{
      key_type: :text,
      device_col: "device_uid"
    },
    "platform.device_agent_availability" => %{
      key_type: :uuid,
      device_col: "device_uid",
      unique_col: "agent_id"
    },
    "platform.device_availability_evidence" => %{
      key_type: :composite_text,
      device_col: "device_uid"
    },
    "platform.device_composite_check_results" => %{
      key_type: :uuid,
      device_col: "device_uid",
      unique_col: "check_id"
    },
    "platform.declarative_check_instances" => %{
      key_type: :uuid,
      device_col: "device_uid"
    },
    "platform.declarative_check_edge_observations" => %{
      key_type: :uuid,
      device_col: "device_uid"
    },
    "platform.device_alias_states" => %{
      key_type: :uuid,
      device_col: "device_id",
      extra_where: "AND t.state IN #{@active_alias_states}"
    },
    "platform.discovered_interfaces" => %{
      key_type: :composite_text,
      device_col: "device_id",
      unique_col: "interface_uid"
    },
    "platform.interface_settings" => %{
      key_type: :uuid,
      device_col: "device_id",
      unique_col: "interface_uid",
      touch_updated_at: true
    },
    "platform.anomaly_episodes" => %{
      key_type: :text,
      device_col: "device_uid",
      set_clause: "device_uid = $2, updated_at = (now() AT TIME ZONE 'utc')"
    },
    "platform.endpoint_inventory_scans" => %{
      key_type: :uuid,
      device_col: "device_uid"
    },
    "platform.endpoint_inventory_artifacts" => %{
      key_type: :uuid,
      device_col: "device_uid"
    },
    "platform.endpoint_inventory_packages" => %{
      key_type: :uuid,
      device_col: "device_uid"
    },
    "platform.virtualization_guests" => %{
      key_type: :uuid,
      device_col: "device_uid",
      set_clause: "device_uid = $2, updated_at = NOW()"
    },
    "platform.virtualization_hosts" => %{
      key_type: :uuid,
      device_col: "device_uid",
      set_clause: "device_uid = $2, updated_at = NOW()"
    },
    "platform.virtualization_network_interfaces" => %{
      key_type: :uuid,
      device_col: "device_uid",
      set_clause: "device_uid = $2, updated_at = NOW()"
    },
    "platform.virtualization_host_disks" => %{
      key_type: :uuid,
      device_col: "device_uid",
      set_clause: "device_uid = $2, updated_at = NOW()"
    },
    "platform.ansible_awx_host_memberships" => %{
      key_type: :uuid,
      device_col: "canonical_device_uid",
      set_clause: "canonical_device_uid = $2, updated_at = NOW()"
    }
  }

  @type mode :: :dry_run | :apply

  @type table_report :: %{
          candidates: non_neg_integer(),
          repaired: non_neg_integer(),
          skipped_non_live_terminal: non_neg_integer(),
          skipped_anchor_blocked: non_neg_integer(),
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
          total_candidates: non_neg_integer(),
          total_repaired: non_neg_integer()
        }

  @type validated_config :: %{
          mode: mode(),
          confirm_apply: boolean(),
          tables: [StrandedRowInventory.t()],
          batch_size: pos_integer(),
          pause_ms: non_neg_integer(),
          max_batches_per_job: pos_integer(),
          max_depth: pos_integer(),
          cursor: %{optional(String.t()) => term()},
          completed_tables: [String.t()]
        }

  @doc "Default row batch size per table query."
  @spec default_batch_size() :: pos_integer()
  def default_batch_size, do: @default_batch_size

  @doc "Maximum permitted row batch size."
  @spec max_batch_size() :: pos_integer()
  def max_batch_size, do: @max_batch_size

  @doc "Default inter-batch pause in milliseconds."
  @spec default_pause_ms() :: non_neg_integer()
  def default_pause_ms, do: @default_pause_ms

  @doc "Maximum permitted inter-batch pause in milliseconds."
  @spec max_pause_ms() :: non_neg_integer()
  def max_pause_ms, do: @max_pause_ms

  @doc "Default maximum batches processed per Oban execution."
  @spec default_max_batches_per_job() :: pos_integer()
  def default_max_batches_per_job, do: @default_max_batches_per_job

  @doc "Maximum permitted batches per Oban execution."
  @spec max_batches_per_job() :: pos_integer()
  def max_batches_per_job, do: @max_batches_per_job

  @impl Oban.Worker
  def perform(%Oban.Job{args: args}) do
    case validate_args(args) do
      {:ok, config} ->
        case run_config(config) do
          {:ok, report} -> maybe_enqueue_continuation(report, config)
          {:error, reason} -> {:error, reason}
        end

      {:error, reason} ->
        {:discard, reason}
    end
  end

  @doc """
  Validates and normalizes job arguments without touching the database.
  """
  @spec validate_args(map()) :: {:ok, validated_config()} | {:error, term()}
  def validate_args(args) when is_map(args) do
    raw_mode = fetch_arg(args, "mode", :mode)
    confirm_apply = fetch_arg(args, "confirm_apply", :confirm_apply) === true

    with {:ok, mode} <- validate_mode(raw_mode, confirm_apply),
         {:ok, tables} <- validate_tables(fetch_arg(args, "tables", :tables)),
         {:ok, batch_size} <-
           validate_bounded_int(
             fetch_arg(args, "batch_size", :batch_size),
             @default_batch_size,
             1,
             @max_batch_size,
             :invalid_batch_size
           ),
         {:ok, pause_ms} <-
           validate_bounded_int(
             fetch_arg(args, "pause_ms", :pause_ms),
             @default_pause_ms,
             0,
             @max_pause_ms,
             :invalid_pause_ms
           ),
         {:ok, max_batches_per_job} <-
           validate_bounded_int(
             fetch_arg(args, "max_batches_per_job", :max_batches_per_job),
             @default_max_batches_per_job,
             1,
             @max_batches_per_job,
             :invalid_max_batches_per_job
           ),
         {:ok, max_depth} <-
           validate_positive_int(fetch_arg(args, "max_depth", :max_depth), @default_max_depth),
         {:ok, cursor} <- validate_cursor(fetch_arg(args, "cursor", :cursor), tables),
         {:ok, completed_tables} <-
           validate_completed_tables(fetch_arg(args, "completed_tables", :completed_tables)) do
      {:ok,
       %{
         mode: mode,
         confirm_apply: confirm_apply,
         tables: tables,
         batch_size: batch_size,
         pause_ms: pause_ms,
         max_batches_per_job: max_batches_per_job,
         max_depth: max_depth,
         cursor: cursor,
         completed_tables: completed_tables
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

  defp run_config(config) do
    started_at = System.monotonic_time(:millisecond)
    actor = SystemActor.system(:identity_stranded_row_repair)
    completed_set = MapSet.new(config.completed_tables)

    state = %{
      tables: init_table_reports(config.tables, completed_set),
      cursor: config.cursor,
      completed_tables: config.completed_tables,
      batches_used: 0,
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
            batches: final_state.batches_used,
            duration_ms: duration_ms
          },
          %{mode: report.mode, status: report.status}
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
    case process_table(entry, rest != [], config, actor, state) do
      {:ok, :table_done, next_state} ->
        process_tables(rest, config, actor, next_state)

      {:ok, :paused, next_state} ->
        {:ok, %{next_state | status: :paused}}

      {:error, _} = error ->
        error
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
    spec = Map.fetch!(@table_specs, entry.table)
    cursor_value = Map.get(state.cursor, entry.table)
    batch_started_at = System.monotonic_time(:millisecond)

    with {:ok, rows} <- fetch_candidate_batch(entry, spec, cursor_value, config.batch_size),
         {:ok, resolution_map} <- resolve_batch_uids(rows, config.max_depth),
         {:ok, batch_stats} <-
           process_batch(entry, spec, rows, resolution_map, config.mode, actor) do
      batch_duration_ms = System.monotonic_time(:millisecond) - batch_started_at
      table_done? = length(rows) < config.batch_size

      :telemetry.execute(
        [:serviceradar, :identity_stranded_row_repair, :batch],
        %{
          candidates: batch_stats.candidates,
          repaired: batch_stats.repaired,
          duration_ms: batch_duration_ms
        },
        %{table: entry.table, mode: config.mode}
      )

      next_state = update_state_after_batch(state, entry.table, rows, batch_stats, table_done?)
      budget_exhausted? = next_state.batches_used >= config.max_batches_per_job
      more_work? = not table_done? or has_more_tables

      cond do
        table_done? ->
          maybe_pause(config.pause_ms, has_more_tables and not budget_exhausted?)
          {:ok, :table_done, next_state}

        budget_exhausted? ->
          {:ok, :paused, next_state}

        true ->
          maybe_pause(config.pause_ms, more_work?)
          process_table(entry, has_more_tables, config, actor, next_state)
      end
    end
  end

  defp update_state_after_batch(state, table, rows, batch_stats, table_done?) do
    prev = Map.fetch!(state.tables, table)

    updated = %{
      candidates: prev.candidates + batch_stats.candidates,
      repaired: prev.repaired + batch_stats.repaired,
      skipped_non_live_terminal:
        prev.skipped_non_live_terminal + batch_stats.skipped_non_live_terminal,
      skipped_anchor_blocked: prev.skipped_anchor_blocked + batch_stats.skipped_anchor_blocked,
      cycles: prev.cycles + batch_stats.cycles,
      depth_exceeded: prev.depth_exceeded + batch_stats.depth_exceeded,
      batches: prev.batches + 1,
      complete: table_done?
    }

    next_cursor =
      if table_done? do
        Map.delete(state.cursor, table)
      else
        {last_key, _uid} = List.last(rows)
        Map.put(state.cursor, table, last_key)
      end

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
        {:ok, Enum.map(rows, &decode_candidate_row(&1, spec.key_type))}

      {:error, _} = error ->
        error
    end
  end

  defp build_candidate_query(
         entry,
         %{device_col: :stateful_alert_group_key},
         cursor_value,
         batch_size
       ) do
    {cursor_sql, cursor_params, limit_idx} =
      cursor_clause(entry.keyset_column, :uuid, cursor_value, 1)

    sql = """
    SELECT t.id::text,
           CASE
             WHEN EXISTS (
               SELECT 1
               FROM platform.merge_audit AS m
               WHERE m.from_device_id = substring(t.group_key FROM '(?:^|\\|)device_id=([^|]+)')
                 AND m.reason IS DISTINCT FROM 'unmerge'
             ) THEN substring(t.group_key FROM '(?:^|\\|)device_id=([^|]+)')
             ELSE t.group_values->>'device_id'
           END AS candidate_device_uid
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

  defp build_candidate_query(entry, spec, cursor_value, batch_size) do
    {select_cols, order_cols} = keyset_select_and_order(entry.keyset_column, spec.key_type)

    {cursor_sql, cursor_params, limit_idx} =
      cursor_clause(entry.keyset_column, spec.key_type, cursor_value, 1)

    extra_where = Map.get(spec, :extra_where, "")
    dcol = spec.device_col

    sql = """
    SELECT #{select_cols}, t.#{dcol}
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

    {sql, cursor_params ++ [batch_size]}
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

  defp decode_candidate_row([key, uid], type) when type in [:bigint, :uuid, :text] do
    {key, uid}
  end

  defp decode_candidate_row(row, :composite_text) do
    {keys, [uid]} = Enum.split(row, length(row) - 1)
    {keys, uid}
  end

  defp resolve_batch_uids([], _max_depth), do: {:ok, %{}}

  defp resolve_batch_uids(rows, max_depth) do
    uids =
      rows
      |> Enum.map(fn {_key, uid} -> uid end)
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()

    case uids do
      [] -> {:ok, %{}}
      uids -> MergeChainResolver.resolve_batch(uids, max_depth: max_depth)
    end
  end

  defp process_batch(_entry, _spec, [], _resolution_map, _mode, _actor) do
    {:ok, empty_batch_stats()}
  end

  defp process_batch(entry, spec, rows, resolution_map, mode, actor) do
    {stats, repairable_groups} = classify_batch(rows, resolution_map)

    case mode do
      :dry_run ->
        {:ok, stats}

      :apply ->
        apply_groups(entry, spec, repairable_groups, actor, stats)
    end
  end

  defp classify_batch(rows, resolution_map) do
    {stats, grouped} =
      Enum.reduce(rows, {empty_batch_stats(), %{}}, fn {key, from_uid}, {acc, groups} ->
        case Map.get(resolution_map, from_uid, :unchanged) do
          :unchanged ->
            {acc, groups}

          {:error, {:cycle_detected, _path}} ->
            {%{acc | cycles: acc.cycles + 1}, groups}

          {:error, {:max_depth_exceeded, _path}} ->
            {%{acc | depth_exceeded: acc.depth_exceeded + 1}, groups}

          {:ok, _to_uid, %{status: status}} when status != :live ->
            {%{acc | skipped_non_live_terminal: acc.skipped_non_live_terminal + 1}, groups}

          {:ok, to_uid, %{status: :live}} when to_uid == from_uid ->
            {acc, groups}

          {:ok, to_uid, %{status: :live}} ->
            next_acc = %{acc | candidates: acc.candidates + 1}
            next_groups = Map.update(groups, {from_uid, to_uid}, [key], &[key | &1])
            {next_acc, next_groups}
        end
      end)

    ordered_groups =
      grouped
      |> Enum.sort_by(fn {pair, _keys} -> pair end)
      |> Enum.map(fn {{from_uid, to_uid}, rev_keys} ->
        {from_uid, to_uid, Enum.reverse(rev_keys)}
      end)

    {stats, ordered_groups}
  end

  defp apply_groups(_entry, _spec, [], _actor, stats), do: {:ok, stats}

  defp apply_groups(entry, spec, groups, actor, stats) do
    Enum.reduce_while(groups, {:ok, stats}, fn {from_uid, to_uid, keys}, {:ok, acc} ->
      case apply_group(entry, spec, from_uid, to_uid, keys, actor) do
        {:ok,
         %{
           repaired: repaired,
           skipped_non_live_terminal: non_live,
           skipped_anchor_blocked: blocked
         }} ->
          {:cont,
           {:ok,
            %{
              acc
              | repaired: acc.repaired + repaired,
                skipped_non_live_terminal: acc.skipped_non_live_terminal + non_live,
                skipped_anchor_blocked: acc.skipped_anchor_blocked + blocked
            }}}

        {:error, _} = error ->
          {:halt, error}
      end
    end)
  end

  defp apply_group(entry, spec, from_uid, to_uid, keys, actor) do
    Repo.transaction(fn ->
      case lock_devices_and_check_live(from_uid, to_uid) do
        {:ok, :live} ->
          case apply_table_strategy(entry, spec, from_uid, to_uid, keys, actor) do
            {:ok, result} -> result
            {:error, reason} -> Repo.rollback(reason)
          end

        {:ok, :non_live} ->
          %{repaired: 0, skipped_non_live_terminal: length(keys), skipped_anchor_blocked: 0}

        {:error, reason} ->
          Repo.rollback(reason)
      end
    end)
  end

  defp lock_devices_and_check_live(from_uid, to_uid) do
    pair = Enum.sort(Enum.uniq([from_uid, to_uid]))

    sql = """
    SELECT uid, deleted_at IS NOT NULL AS is_deleted
    FROM platform.ocsf_devices
    WHERE uid = ANY($1::text[])
    ORDER BY uid ASC
    FOR NO KEY UPDATE
    """

    case Repo.query(sql, [pair]) do
      {:ok, %{rows: rows}} ->
        if Enum.any?(rows, fn [uid, is_deleted] -> uid == to_uid and is_deleted == false end) do
          {:ok, :live}
        else
          {:ok, :non_live}
        end

      {:error, _} = error ->
        error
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
    WHERE #{spec.device_col} = $1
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
         spec,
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
             WHERE #{spec.device_col} = $1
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
    dcol = spec.device_col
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
    source_kinds = Enum.map(keys, fn [_dev, kind, _inst, _rep] -> kind end)
    source_instances = Enum.map(keys, fn [_dev, _kind, inst, _rep] -> inst end)
    reporter_agent_ids = Enum.map(keys, fn [_dev, _kind, _inst, rep] -> rep end)

    sql = """
    WITH target_keys(source_kind, source_instance, reporter_agent_id) AS (
      SELECT *
      FROM UNNEST($3::text[], $4::text[], $5::text[])
    ),
    moved AS (
      DELETE FROM platform.device_availability_evidence AS e
      USING target_keys AS tk
      WHERE e.device_uid = $1
        AND e.source_kind = tk.source_kind
        AND e.source_instance = tk.source_instance
        AND e.reporter_agent_id = tk.reporter_agent_id
      RETURNING e.*
    )
    INSERT INTO platform.device_availability_evidence AS e
      (device_uid, source_kind, source_instance, reporter_agent_id, authority_class, state,
       observed_at, expires_at, state_since, confirmations, reporter_eligible, detail, updated_at)
    SELECT $2, source_kind, source_instance, reporter_agent_id, authority_class, state,
           observed_at, expires_at, state_since, confirmations, reporter_eligible, detail,
           (now() AT TIME ZONE 'utc')
    FROM moved
    ON CONFLICT (device_uid, source_kind, source_instance, reporter_agent_id) DO UPDATE
      SET authority_class = EXCLUDED.authority_class,
          state = EXCLUDED.state,
          observed_at = EXCLUDED.observed_at,
          expires_at = EXCLUDED.expires_at,
          state_since = EXCLUDED.state_since,
          confirmations = EXCLUDED.confirmations,
          reporter_eligible = EXCLUDED.reporter_eligible,
          detail = EXCLUDED.detail,
          updated_at = EXCLUDED.updated_at
      WHERE EXCLUDED.observed_at > e.observed_at
    """

    case Repo.query(sql, [from_uid, to_uid, source_kinds, source_instances, reporter_agent_ids]) do
      {:ok, _result} ->
        {:ok,
         %{
           repaired: length(keys),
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
    case Reassignments.reassign_stateful_alert_rule_states_by_ids(from_uid, to_uid, keys) do
      {:ok, count} ->
        {:ok, %{repaired: count, skipped_non_live_terminal: 0, skipped_anchor_blocked: 0}}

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
    case DeclarativeCheckInstance.reassign_device(from_uid, to_uid, actor: actor, ids: keys) do
      :ok ->
        {:ok, %{repaired: length(keys), skipped_non_live_terminal: 0, skipped_anchor_blocked: 0}}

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
    case DeclarativeCheckEdgeObservation.reassign_device(from_uid, to_uid,
           actor: actor,
           ids: keys
         ) do
      :ok ->
        {:ok, %{repaired: length(keys), skipped_non_live_terminal: 0, skipped_anchor_blocked: 0}}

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

  defp key_array_filter(col, :bigint, idx), do: {"$#{idx}::bigint[]", col}
  defp key_array_filter(col, :uuid, idx), do: {"$#{idx}::text[]::uuid[]", col}
  defp key_array_filter(col, :text, idx), do: {"$#{idx}::text[]", col}

  defp maybe_enqueue_continuation(%{status: :completed}, _config), do: :ok

  defp maybe_enqueue_continuation(%{status: :paused} = report, config) do
    args =
      maybe_put_confirm_apply(
        %{
          "mode" => Atom.to_string(config.mode),
          "tables" => Enum.map(config.tables, & &1.table),
          "batch_size" => config.batch_size,
          "pause_ms" => config.pause_ms,
          "max_batches_per_job" => config.max_batches_per_job,
          "max_depth" => config.max_depth,
          "cursor" => report.cursor,
          "completed_tables" => report.completed_tables
        },
        config.mode,
        config.confirm_apply
      )

    args
    |> new()
    |> ObanSupport.safe_insert()
    |> case do
      {:ok, _job} -> :ok
      {:error, reason} -> {:error, {:continuation_enqueue_failed, reason}}
    end
  end

  defp maybe_put_confirm_apply(args, :apply, true), do: Map.put(args, "confirm_apply", true)
  defp maybe_put_confirm_apply(args, _mode, _confirm), do: args

  defp init_table_reports(tables, completed_set) do
    Map.new(tables, fn entry ->
      {entry.table,
       %{
         candidates: 0,
         repaired: 0,
         skipped_non_live_terminal: 0,
         skipped_anchor_blocked: 0,
         cycles: 0,
         depth_exceeded: 0,
         batches: 0,
         complete: MapSet.member?(completed_set, entry.table)
       }}
    end)
  end

  defp build_report(mode, state) do
    {total_candidates, total_repaired} =
      Enum.reduce(state.tables, {0, 0}, fn {_table, stats}, {cand, rep} ->
        {cand + stats.candidates, rep + stats.repaired}
      end)

    %{
      mode: mode,
      status: state.status,
      tables: state.tables,
      cursor: state.cursor,
      completed_tables: state.completed_tables,
      total_candidates: total_candidates,
      total_repaired: total_repaired
    }
  end

  defp empty_batch_stats do
    %{
      candidates: 0,
      repaired: 0,
      skipped_non_live_terminal: 0,
      skipped_anchor_blocked: 0,
      cycles: 0,
      depth_exceeded: 0
    }
  end

  defp fetch_arg(args, str_key, atom_key) do
    if Map.has_key?(args, str_key) do
      Map.get(args, str_key)
    else
      Map.get(args, atom_key)
    end
  end

  defp validate_mode(nil, _confirm_apply), do: {:ok, :dry_run}
  defp validate_mode("dry_run", _confirm_apply), do: {:ok, :dry_run}
  defp validate_mode(:dry_run, _confirm_apply), do: {:ok, :dry_run}
  defp validate_mode("apply", true), do: {:ok, :apply}
  defp validate_mode(:apply, true), do: {:ok, :apply}
  defp validate_mode("apply", false), do: {:error, :apply_confirmation_required}
  defp validate_mode(:apply, false), do: {:error, :apply_confirmation_required}
  defp validate_mode(other, _confirm_apply), do: {:error, {:invalid_mode, other}}

  defp validate_tables(nil), do: {:ok, StrandedRowInventory.reassignable_entries()}

  defp validate_tables(tables) when is_list(tables) do
    StrandedRowInventory.validate_table_selection(tables)
  end

  defp validate_tables(other), do: {:error, {:invalid_tables, other}}

  defp validate_bounded_int(nil, default, _min, _max, _err), do: {:ok, default}

  defp validate_bounded_int(value, _default, min, max, _err)
       when is_integer(value) and value >= min and value <= max do
    {:ok, value}
  end

  defp validate_bounded_int(value, _default, _min, _max, err), do: {:error, {err, value}}

  defp validate_positive_int(nil, default), do: {:ok, default}

  defp validate_positive_int(value, _default) when is_integer(value) and value > 0,
    do: {:ok, value}

  defp validate_positive_int(value, _default), do: {:error, {:invalid_max_depth, value}}

  defp validate_cursor(nil, _tables), do: {:ok, %{}}

  defp validate_cursor(cursor, tables) when is_map(cursor) do
    allowed_tables = Map.new(tables, &{&1.table, &1})

    Enum.reduce_while(cursor, {:ok, %{}}, fn {table, value}, {:ok, acc} ->
      case validate_cursor_entry(table, value, allowed_tables) do
        :ok -> {:cont, {:ok, Map.put(acc, table, value)}}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  defp validate_cursor(other, _tables), do: {:error, {:invalid_cursor, other}}

  defp validate_cursor_entry(table, value, _allowed_tables) when not is_binary(table) do
    {:error, {:invalid_cursor, table, value}}
  end

  defp validate_cursor_entry(table, value, allowed_tables) do
    case Map.fetch(allowed_tables, table) do
      :error ->
        {:error, {:invalid_cursor_table, table}}

      {:ok, entry} ->
        spec = Map.fetch!(@table_specs, table)

        if valid_cursor_value?(value, entry.keyset_column, spec.key_type) do
          :ok
        else
          {:error, {:invalid_cursor_value, table, value}}
        end
    end
  end

  defp valid_cursor_value?(value, _col, :bigint), do: is_integer(value)
  defp valid_cursor_value?(value, _col, :text), do: is_binary(value) and value != ""

  defp valid_cursor_value?(value, _col, :uuid) do
    is_binary(value) and match?({:ok, _}, UUID.cast(value))
  end

  defp valid_cursor_value?(values, cols, :composite_text) when is_list(cols) do
    is_list(values) and length(values) == length(cols) and Enum.all?(values, &is_binary/1)
  end

  defp valid_cursor_value?(_value, _col, _type), do: false

  defp validate_completed_tables(nil), do: {:ok, []}

  defp validate_completed_tables(tables) when is_list(tables) do
    if Enum.all?(tables, &is_binary/1) do
      {:ok, Enum.uniq(tables)}
    else
      {:error, {:invalid_completed_tables, tables}}
    end
  end

  defp validate_completed_tables(other), do: {:error, {:invalid_completed_tables, other}}
end
