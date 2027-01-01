defmodule ServiceRadar.Accounting.TrafficService do
  @moduledoc """
  Shared API-first domain service for 95th-percentile traffic billing accounts,
  port memberships, period finalization, 12-period historical comparisons,
  aggregated multi-port backbone capacity, and dual-axis traffic + error/discard
  analytics.
  """

  alias ServiceRadar.Accounting.BackboneCapacityGroup
  alias ServiceRadar.Accounting.BillingAccount
  alias ServiceRadar.Accounting.BillingPeriod
  alias ServiceRadar.Accounting.BillingPortMember
  alias ServiceRadar.Accounting.PercentileCalculator
  alias ServiceRadar.Accounting.PeriodCloseWorker
  alias ServiceRadar.Accounting.StatementPdf
  alias ServiceRadar.Accounting.StatementStore
  alias ServiceRadar.Analytics.StarRocks.Env, as: StarRocksEnv
  alias ServiceRadar.Analytics.StarRocks.MetricConsumers
  alias ServiceRadar.Analytics.StarRocks.Query, as: StarRocksQuery
  alias ServiceRadar.Analytics.StarRocks.Readers
  alias ServiceRadar.Repo

  require Ash.Query

  @bucket_seconds PercentileCalculator.bucket_seconds()
  @lookback_seconds PercentileCalculator.lookback_seconds()

  @doc "Lists all traffic billing accounts visible to `actor`."
  @spec list_accounts(keyword()) :: {:ok, [BillingAccount.t()]} | {:error, term()}
  def list_accounts(opts \\ []) do
    BillingAccount
    |> Ash.Query.sort(name: :asc)
    |> Ash.Query.load([:port_members])
    |> Ash.read(ash_opts(opts))
  end

  @doc "Fetches a single billing account by UUID."
  @spec get_account(String.t(), keyword()) :: {:ok, BillingAccount.t()} | {:error, term()}
  def get_account(id, opts \\ []) do
    BillingAccount
    |> Ash.Query.for_read(:by_id, %{id: id})
    |> Ash.Query.load([:port_members])
    |> Ash.read_one(ash_opts(opts))
    |> case do
      {:ok, nil} -> {:error, :not_found}
      {:ok, account} -> {:ok, account}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc "Creates a traffic billing account."
  @spec create_account(map(), keyword()) :: {:ok, BillingAccount.t()} | {:error, term()}
  def create_account(attrs, opts \\ []) do
    BillingAccount
    |> Ash.Changeset.for_create(:create, attrs)
    |> Ash.create(ash_opts(opts))
  end

  @doc "Updates a traffic billing account."
  @spec update_account(BillingAccount.t(), map(), keyword()) ::
          {:ok, BillingAccount.t()} | {:error, term()}
  def update_account(account, attrs, opts \\ []) do
    account
    |> Ash.Changeset.for_update(:update, attrs)
    |> Ash.update(ash_opts(opts))
  end

  @doc "Deletes a traffic billing account."
  @spec delete_account(BillingAccount.t(), keyword()) :: :ok | {:error, term()}
  def delete_account(account, opts \\ []) do
    Ash.destroy(account, ash_opts(opts))
  end

  @doc "Adds a member interface port to a billing account."
  @spec add_port_member(String.t(), map(), keyword()) ::
          {:ok, BillingPortMember.t()} | {:error, term()}
  def add_port_member(billing_account_id, attrs, opts \\ []) do
    BillingPortMember
    |> Ash.Changeset.for_create(:create, Map.put(attrs, "billing_account_id", billing_account_id))
    |> Ash.create(ash_opts(opts))
  end

  @doc "Removes a member port by ID."
  @spec remove_port_member(String.t(), String.t(), keyword()) :: :ok | {:error, term()}
  def remove_port_member(billing_account_id, port_member_id, opts \\ []) do
    BillingPortMember
    |> Ash.Query.filter(id == ^port_member_id and billing_account_id == ^billing_account_id)
    |> Ash.read_one(ash_opts(opts))
    |> case do
      {:ok, nil} -> {:error, :not_found}
      {:ok, member} -> Ash.destroy(member, ash_opts(opts))
      {:error, reason} -> {:error, reason}
    end
  end

  @doc "Lists up to `limit` most recent periods for a billing account."
  @spec list_periods(String.t(), keyword()) :: {:ok, [BillingPeriod.t()]} | {:error, term()}
  def list_periods(billing_account_id, opts \\ []) do
    limit = opts |> Keyword.get(:limit, 13) |> min(120) |> max(1)

    BillingPeriod
    |> Ash.Query.for_read(:by_account, %{billing_account_id: billing_account_id})
    |> Ash.Query.limit(limit)
    |> Ash.read(ash_opts(opts))
  end

  @doc "Lists up to `limit` periods strictly preceding `before_start`."
  @spec list_prior_periods(String.t(), DateTime.t(), keyword()) ::
          {:ok, [BillingPeriod.t()]} | {:error, term()}
  def list_prior_periods(billing_account_id, %DateTime{} = before_start, opts \\ []) do
    limit = opts |> Keyword.get(:limit, 12) |> min(120) |> max(1)

    BillingPeriod
    |> Ash.Query.for_read(:by_account, %{billing_account_id: billing_account_id})
    |> Ash.Query.filter(period_start < ^before_start)
    |> Ash.Query.limit(limit)
    |> Ash.read(ash_opts(opts))
  end

  @doc "Fetches a single billing period by ID."
  @spec get_period(String.t(), keyword()) :: {:ok, BillingPeriod.t()} | {:error, term()}
  def get_period(id, opts \\ []) do
    BillingPeriod
    |> Ash.Query.for_read(:by_id, %{id: id})
    |> Ash.read_one(ash_opts(opts))
    |> case do
      {:ok, nil} -> {:error, :not_found}
      {:ok, period} -> {:ok, period}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Computes exact 95th-percentile billing stats on the active telemetry backend
  (CNPG `percentile_disc` or StarRocks `ROW_NUMBER + CEIL`), renders and
  persists the immutable vector-chart PDF statement artifact and closed
  `platform.billing_periods` row inside one database transaction.

  Idempotent for an already-closed `(billing_account_id, period_start, period_end)`
  window: returns the existing closed period unchanged.
  """
  @spec finalize_period(BillingAccount.t(), DateTime.t(), DateTime.t(), keyword()) ::
          {:ok, BillingPeriod.t()} | {:error, term()}
  def finalize_period(
        %BillingAccount{} = account,
        %DateTime{} = period_start,
        %DateTime{} = period_end,
        opts \\ []
      ) do
    now = Keyword.get(opts, :now, DateTime.utc_now())

    with :ok <- validate_finalizable_window(period_start, period_end, now) do
      case existing_period(account.id, period_start, period_end, opts) do
        {:ok, %BillingPeriod{status: "closed"} = existing} ->
          with :ok <- maybe_enqueue_auto_email(account, existing, opts) do
            {:ok, existing}
          end

        {:ok, nil} ->
          do_finalize_period(account, period_start, period_end, Keyword.put(opts, :now, now))

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  @doc """
  Lists current + 12 prior periods comparison payload combining finalized snapshots.
  """
  @spec twelve_period_comparison(String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def twelve_period_comparison(billing_account_id, opts \\ []) do
    with {:ok, periods} <- list_periods(billing_account_id, Keyword.put(opts, :limit, 13)) do
      ordered = Enum.reverse(periods)
      current = List.last(ordered)
      prior = if ordered == [], do: [], else: Enum.drop(ordered, -1)

      {:ok,
       %{
         billing_account_id: billing_account_id,
         current_period: current,
         prior_periods: prior,
         periods: ordered,
         total_in_bytes: Enum.reduce(ordered, 0, &(&1.total_in_bytes + &2)),
         total_out_bytes: Enum.reduce(ordered, 0, &(&1.total_out_bytes + &2)),
         max_p95_billable_bps: ordered |> Enum.map(& &1.p95_billable_bps) |> Enum.max(fn -> 0 end)
       }}
    end
  end

  @doc "Lists backbone capacity groups."
  @spec list_backbone_groups(keyword()) :: {:ok, [BackboneCapacityGroup.t()]} | {:error, term()}
  def list_backbone_groups(opts \\ []) do
    BackboneCapacityGroup
    |> Ash.Query.sort(name: :asc)
    |> Ash.read(ash_opts(opts))
  end

  @doc "Creates a backbone capacity group."
  @spec create_backbone_group(map(), keyword()) ::
          {:ok, BackboneCapacityGroup.t()} | {:error, term()}
  def create_backbone_group(attrs, opts \\ []) do
    BackboneCapacityGroup
    |> Ash.Changeset.for_create(:create, attrs)
    |> Ash.create(ash_opts(opts))
  end

  @doc """
  Computes aggregated backbone capacity series (per-link and combined) and
  `Now/Avg/Max/95th/Total` summary table for a backbone group on the active backend.
  """
  @spec backbone_group_series(String.t(), DateTime.t(), DateTime.t(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def backbone_group_series(group_id, %DateTime{} = start_dt, %DateTime{} = end_dt, opts \\ []) do
    with :ok <- validate_positive_window(start_dt, end_dt),
         {:ok, group} <- get_backbone_group(group_id, opts) do
      ports = Map.get(group.members || %{}, "ports", [])
      member_keys = Enum.map(ports, &port_key_from_map/1)

      with {:ok, samples} <- fetch_port_bucket_samples(ports, start_dt, end_dt, opts) do
        agg =
          PercentileCalculator.aggregate_backbone(samples,
            member_ports: member_keys,
            window_start: start_dt,
            window_end: end_dt
          )

        {:ok,
         Map.merge(agg, %{
           group_id: group.id,
           group_name: group.name,
           window_start: DateTime.to_iso8601(start_dt),
           window_end: DateTime.to_iso8601(end_dt)
         })}
      end
    end
  end

  @doc """
  Returns dual-axis interface traffic (bps) paired with packet errors and
  discards (err/s) derived from cumulative SNMP counters for a single
  `(device_uid, interface_uid)` pair.
  """
  @spec dual_axis_interface_series(String.t(), DateTime.t(), DateTime.t(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def dual_axis_interface_series(
        interface_uid,
        %DateTime{} = start_dt,
        %DateTime{} = end_dt,
        opts \\ []
      )
      when is_binary(interface_uid) do
    with :ok <- validate_positive_window(start_dt, end_dt),
         {:ok, device_uid} <- require_device_uid(Keyword.get(opts, :device_uid)),
         {:ok, points} <-
           fetch_dual_axis_points(device_uid, interface_uid, start_dt, end_dt, opts) do
      {:ok,
       %{
         device_uid: device_uid,
         interface_uid: interface_uid,
         window_start: DateTime.to_iso8601(start_dt),
         window_end: DateTime.to_iso8601(end_dt),
         points: points
       }}
    end
  end

  defp do_finalize_period(account, period_start, period_end, opts) do
    expected_buckets = expected_bucket_count(period_start, period_end)

    with {:ok, members} <- resolve_active_members(account, opts),
         {:ok, calc} <-
           compute_backend_period_stats(
             account,
             members,
             period_start,
             period_end,
             expected_buckets,
             opts
           ),
         {:ok, history} <-
           list_prior_periods(account.id, period_start, Keyword.put(opts, :limit, 12)) do
      billable_mbps = Decimal.div(Decimal.new(calc.p95_billable_bps), Decimal.new(1_000_000))
      estimated = Decimal.round(Decimal.mult(billable_mbps, account.rate_per_mbps), 4)

      history_rows =
        history
        |> Enum.reverse()
        |> Enum.map(fn p ->
          %{
            label: Date.to_iso8601(DateTime.to_date(p.period_start)),
            p95_billable_bps: p.p95_billable_bps
          }
        end)
        |> Kernel.++([
          %{
            label: Date.to_iso8601(DateTime.to_date(period_start)),
            p95_billable_bps: calc.p95_billable_bps
          }
        ])

      period_label = "#{DateTime.to_date(period_start)} to #{DateTime.to_date(period_end)}"

      {pdf_bytes, sha256} =
        StatementPdf.render_traffic_statement(%{
          account_name: account.name,
          customer_name: account.customer_name,
          period_label: period_label,
          calculation_method: calc.calculation_method,
          commitment_bps: calc.commitment_bps,
          p95_in_bps: calc.p95_in_bps,
          p95_out_bps: calc.p95_out_bps,
          p95_billable_bps: calc.p95_billable_bps,
          overage_bps: calc.overage_bps,
          headroom_bps: calc.headroom_bps,
          total_in_bytes: calc.total_in_bytes,
          total_out_bytes: calc.total_out_bytes,
          observed_bucket_count: calc.observed_bucket_count,
          expected_bucket_count: calc.expected_bucket_count,
          incomplete_bucket_count: calc.incomplete_bucket_count,
          series: calc.series,
          history: history_rows,
          ports:
            Enum.map(members, fn m ->
              %{
                device_uid: m.device_uid,
                interface_uid: m.interface_uid,
                label: m.label,
                capacity_bps: m.capacity_bps
              }
            end)
        })

      artifact_ref =
        "accounting/traffic/#{account.id}/#{DateTime.to_unix(period_start, :microsecond)}-#{DateTime.to_unix(period_end, :microsecond)}.pdf"

      now = Keyword.get(opts, :now, DateTime.utc_now())

      attrs = %{
        billing_account_id: account.id,
        period_start: period_start,
        period_end: period_end,
        status: "closed",
        calculation_method: calc.calculation_method,
        commitment_bps: calc.commitment_bps,
        p95_in_bps: calc.p95_in_bps,
        p95_out_bps: calc.p95_out_bps,
        p95_billable_bps: calc.p95_billable_bps,
        avg_in_bps: calc.avg_in_bps,
        avg_out_bps: calc.avg_out_bps,
        max_in_bps: calc.max_in_bps,
        max_out_bps: calc.max_out_bps,
        total_in_bytes: calc.total_in_bytes,
        total_out_bytes: calc.total_out_bytes,
        overage_bps: calc.overage_bps,
        headroom_bps: calc.headroom_bps,
        estimated_amount: estimated,
        observed_bucket_count: calc.observed_bucket_count,
        expected_bucket_count: calc.expected_bucket_count,
        incomplete_bucket_count: calc.incomplete_bucket_count,
        statement_artifact_ref: artifact_ref,
        statement_sha256: sha256,
        closed_at: now,
        metadata: %{"backend" => Atom.to_string(active_backend(opts))}
      }

      persist_closed_period(
        account,
        period_start,
        period_end,
        artifact_ref,
        pdf_bytes,
        period_label,
        attrs,
        opts
      )
    end
  end

  defp persist_closed_period(
         account,
         period_start,
         period_end,
         artifact_ref,
         pdf_bytes,
         period_label,
         attrs,
         opts
       ) do
    tx_result =
      Repo.transaction(fn ->
        with {:ok, _stored} <-
               StatementStore.put(artifact_ref, pdf_bytes,
                 metadata: %{"billing_account_id" => account.id, "period_label" => period_label}
               ),
             {:ok, period} <-
               BillingPeriod
               |> Ash.Changeset.for_create(:create, attrs)
               |> Ash.create(ash_opts(opts)) do
          period
        else
          {:error, reason} -> Repo.rollback(reason)
        end
      end)

    case tx_result do
      {:ok, period} ->
        with :ok <- maybe_enqueue_auto_email(account, period, opts) do
          {:ok, period}
        end

      {:error, reason} ->
        case existing_period(account.id, period_start, period_end, opts) do
          {:ok, %BillingPeriod{status: "closed"} = existing} ->
            with :ok <- maybe_enqueue_auto_email(account, existing, opts) do
              {:ok, existing}
            end

          _ ->
            {:error, reason}
        end
    end
  end

  defp maybe_enqueue_auto_email(account, period, opts) do
    if Keyword.get(opts, :enqueue_auto_email, true) and account.auto_email_on_close and
         account.recipient_emails != [] and is_nil(period.auto_email_dispatched_at) do
      oban_opts = Keyword.take(opts, [:available_fun, :insert_fun])

      case PeriodCloseWorker.enqueue_email_dispatch("traffic", period.id, oban_opts) do
        {:ok, _job} -> :ok
        {:error, reason} -> {:error, reason}
      end
    else
      :ok
    end
  end

  defp resolve_active_members(account, opts) do
    loaded_res =
      case account.port_members do
        list when is_list(list) -> {:ok, list}
        _ -> load_account_port_members(account, opts)
      end

    with {:ok, members} <- loaded_res do
      case Enum.filter(members, & &1.active) do
        [] -> {:error, :no_active_ports}
        active -> {:ok, active}
      end
    end
  end

  defp load_account_port_members(account, opts) do
    case Ash.load(account, [:port_members], ash_opts(opts)) do
      {:ok, %{port_members: members}} when is_list(members) -> {:ok, members}
      {:ok, _} -> {:ok, []}
      {:error, reason} -> {:error, reason}
    end
  end

  defp compute_backend_period_stats(
         account,
         members,
         period_start,
         period_end,
         expected_buckets,
         opts
       ) do
    lookback_start = DateTime.shift(period_start, second: -@lookback_seconds)

    member_maps =
      Enum.map(members, fn m ->
        %{device_uid: m.device_uid, interface_uid: m.interface_uid, if_index: m.if_index}
      end)

    with {:ok, summary} <-
           execute_backend_percentile_sql(
             account,
             member_maps,
             lookback_start,
             period_start,
             period_end,
             opts
           ),
         {:ok, bucket_samples} <-
           fetch_port_bucket_samples(member_maps, period_start, period_end, opts),
         {:ok, series_calc} <-
           PercentileCalculator.compute(bucket_samples,
             calculation_method: account.calculation_method,
             commitment_bps: account.commitment_bps,
             member_ports: Enum.map(member_maps, &port_key_from_map/1),
             expected_bucket_count: expected_buckets
           ) do
      p95_billable = summary.p95_billable_bps
      commitment = max(account.commitment_bps, 0)

      {:ok,
       %{
         calculation_method: account.calculation_method,
         commitment_bps: commitment,
         p95_in_bps: summary.p95_in_bps,
         p95_out_bps: summary.p95_out_bps,
         p95_billable_bps: p95_billable,
         avg_in_bps: summary.avg_in_bps,
         avg_out_bps: summary.avg_out_bps,
         max_in_bps: summary.max_in_bps,
         max_out_bps: summary.max_out_bps,
         total_in_bytes: summary.total_in_bytes,
         total_out_bytes: summary.total_out_bytes,
         overage_bps: max(0, p95_billable - commitment),
         headroom_bps: max(0, commitment - p95_billable),
         observed_bucket_count: summary.observed_bucket_count,
         expected_bucket_count: max(expected_buckets, summary.observed_bucket_count),
         incomplete_bucket_count: summary.incomplete_bucket_count,
         series: series_calc.series
       }}
    end
  end

  defp execute_backend_percentile_sql(
         account,
         member_maps,
         lookback_start,
         period_start,
         period_end,
         opts
       ) do
    case active_backend(opts) do
      :starrocks ->
        sql =
          PercentileCalculator.starrocks_percentile_sql(account.calculation_method,
            member_ports: member_maps,
            lookback_start: lookback_start,
            period_start: period_start,
            period_end: period_end
          )

        query_fn = Keyword.get(opts, :starrocks_query_fn, &StarRocksQuery.execute/1)

        with {:ok, %{rows: rows}} <- query_fn.(sql) do
          parse_percentile_summary_row(rows)
        end

      :cnpg ->
        sql = PercentileCalculator.cnpg_percentile_sql(account.calculation_method)
        query_fn = Keyword.get(opts, :cnpg_query_fn, &Repo.query/2)

        with {:ok, %{rows: rows}} <-
               query_fn.(sql, [
                 lookback_start,
                 period_start,
                 period_end,
                 Ecto.UUID.dump!(account.id)
               ]) do
          parse_percentile_summary_row(rows)
        end
    end
  end

  defp parse_percentile_summary_row([
         [p95_in, p95_out, p95_billable, avg_in, avg_out, max_in, max_out, obs, inc, in_b, out_b]
       ]) do
    {:ok,
     %{
       p95_in_bps: to_non_neg_int(p95_in),
       p95_out_bps: to_non_neg_int(p95_out),
       p95_billable_bps: to_non_neg_int(p95_billable),
       avg_in_bps: to_non_neg_int(avg_in),
       avg_out_bps: to_non_neg_int(avg_out),
       max_in_bps: to_non_neg_int(max_in),
       max_out_bps: to_non_neg_int(max_out),
       observed_bucket_count: to_non_neg_int(obs),
       incomplete_bucket_count: to_non_neg_int(inc),
       total_in_bytes: to_non_neg_int(in_b),
       total_out_bytes: to_non_neg_int(out_b)
     }}
  end

  defp parse_percentile_summary_row([]) do
    {:ok,
     %{
       p95_in_bps: 0,
       p95_out_bps: 0,
       p95_billable_bps: 0,
       avg_in_bps: 0,
       avg_out_bps: 0,
       max_in_bps: 0,
       max_out_bps: 0,
       observed_bucket_count: 0,
       incomplete_bucket_count: 0,
       total_in_bytes: 0,
       total_out_bytes: 0
     }}
  end

  defp parse_percentile_summary_row(other), do: {:error, {:unexpected_percentile_result, other}}

  defp fetch_port_bucket_samples([], _start_dt, _end_dt, _opts), do: {:ok, []}

  defp fetch_port_bucket_samples(ports, start_dt, end_dt, opts) do
    lookback_start = DateTime.shift(start_dt, second: -@lookback_seconds)

    res =
      case active_backend(opts) do
        :starrocks ->
          sql =
            PercentileCalculator.starrocks_port_bucket_series_sql(
              member_ports: ports,
              lookback_start: lookback_start,
              period_start: start_dt,
              period_end: end_dt
            )

          query_fn = Keyword.get(opts, :starrocks_query_fn, &StarRocksQuery.execute/1)
          query_fn.(sql)

        :cnpg ->
          sql = PercentileCalculator.cnpg_port_bucket_series_sql(member_ports: ports)
          query_fn = Keyword.get(opts, :cnpg_query_fn, &Repo.query/2)
          query_fn.(sql, [lookback_start, start_dt, end_dt])
      end

    with {:ok, %{rows: rows}} <- res do
      parse_port_bucket_rows(rows, start_dt)
    end
  end

  defp parse_port_bucket_rows(rows, start_dt) do
    start_bucket_unix =
      Integer.floor_div(DateTime.to_unix(start_dt, :second), @bucket_seconds) * @bucket_seconds

    rows
    |> Enum.reduce_while({:ok, []}, fn [ts, port_key, in_bps, out_bps], {:ok, acc} ->
      case parse_telemetry_datetime(ts) do
        {:ok, dt} ->
          effective_ts =
            if DateTime.to_unix(dt, :second) == start_bucket_unix and
                 DateTime.compare(dt, start_dt) == :lt do
              start_dt
            else
              dt
            end

          sample = %{
            timestamp: effective_ts,
            port_key: to_string(port_key),
            in_bps: to_number(in_bps),
            out_bps: to_number(out_bps)
          }

          {:cont, {:ok, [sample | acc]}}

        {:error, reason} ->
          {:halt, {:error, reason}}
      end
    end)
    |> case do
      {:ok, list} -> {:ok, Enum.reverse(list)}
      {:error, reason} -> {:error, reason}
    end
  end

  defp fetch_dual_axis_points(device_uid, interface_uid, start_dt, end_dt, opts) do
    lookback_start = DateTime.shift(start_dt, second: -@lookback_seconds)

    metrics_sql =
      "'ifHCInOctets','ifHCOutOctets','ifInOctets','ifOutOctets','ifInErrors','ifOutErrors','ifInDiscards','ifOutDiscards'"

    res =
      case active_backend(opts) do
        :starrocks ->
          elapsed = "TIMESTAMPDIFF(MILLISECOND, previous_timestamp, `timestamp`) / 1000.0"
          rate_expr = MetricConsumers.counter_rate_sql(elapsed)

          sql = """
          WITH matched_raw AS (
            SELECT
              `timestamp`,
              gateway_id,
              COALESCE(agent_id, '') AS agent_id,
              series_key,
              device_id,
              metric_name,
              split_part(metric_name, '::', 1) AS base_metric,
              value,
              COALESCE(scale, 1.0) AS scale,
              COALESCE(is_delta, false) AS is_delta,
              counter_width,
              NULLIF(get_json_string(metadata, '$.reset_anchor'), '') AS reset_anchor,
              CAST(get_json_string(metadata, '$.max_counter_rate_per_second') AS DOUBLE) AS max_rate_per_second
            FROM #{StarRocksEnv.table("timeseries_metrics")}
            WHERE metric_type = 'snmp'
              AND split_part(metric_name, '::', 1) IN (#{metrics_sql})
              AND device_id = '#{escape_sql(device_uid)}'
              AND get_json_string(tags, '$.interface_uid') = '#{escape_sql(interface_uid)}'
              AND `timestamp` >= '#{iso_utc(lookback_start)}'
              AND `timestamp` < '#{iso_utc(end_dt)}'
          ),
          ordered AS (
            SELECT
              *,
              LAG(value) OVER (
                PARTITION BY gateway_id, agent_id, series_key, device_id, metric_name
                ORDER BY `timestamp` ASC
              ) AS previous_value,
              LAG(`timestamp`) OVER (
                PARTITION BY gateway_id, agent_id, series_key, device_id, metric_name
                ORDER BY `timestamp` ASC
              ) AS previous_timestamp,
              SUM(CASE WHEN reset_anchor IS NOT NULL THEN 1 ELSE 0 END) OVER (
                PARTITION BY gateway_id, agent_id, series_key, device_id, metric_name
                ORDER BY `timestamp` ASC
                ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW
              ) AS anchor_grp
            FROM matched_raw
          ),
          anchored AS (
            SELECT
              *,
              MAX(reset_anchor) OVER (
                PARTITION BY gateway_id, agent_id, series_key, device_id, metric_name, anchor_grp
              ) AS known_reset_anchor
            FROM ordered
          ),
          with_prev_anchor AS (
            SELECT
              *,
              LAG(known_reset_anchor) OVER (
                PARTITION BY gateway_id, agent_id, series_key, device_id, metric_name
                ORDER BY `timestamp` ASC
              ) AS previous_reset_anchor
            FROM anchored
          ),
          rated AS (
            SELECT
              FROM_UNIXTIME(FLOOR(UNIX_TIMESTAMP(`timestamp`) / 300) * 300) AS bucket_ts,
              base_metric,
              CASE
                WHEN is_delta THEN
                  CASE
                    WHEN value >= 0 THEN (value * scale) / COALESCE(NULLIF(#{elapsed}, 0), 300.0)
                    ELSE NULL
                  END
                WHEN reset_anchor IS NOT NULL AND (
                  LOWER(reset_anchor) IN ('reconnect', 'gap', 'reset', 'true', '1')
                  OR (previous_reset_anchor IS NOT NULL AND reset_anchor <> previous_reset_anchor)
                ) THEN NULL
                WHEN previous_value IS NOT NULL AND `timestamp` > previous_timestamp AND value >= 0 AND previous_value >= 0 THEN
                  (#{rate_expr}) * scale
                ELSE NULL
              END AS rate_per_sec
            FROM with_prev_anchor
            WHERE `timestamp` >= '#{iso_utc(start_dt)}' AND `timestamp` < '#{iso_utc(end_dt)}'
          )
          SELECT bucket_ts, base_metric, AVG(rate_per_sec) AS avg_rate
          FROM rated
          WHERE rate_per_sec IS NOT NULL
          GROUP BY bucket_ts, base_metric
          ORDER BY bucket_ts ASC
          """

          query_fn = Keyword.get(opts, :starrocks_query_fn, &StarRocksQuery.execute/1)
          query_fn.(sql)

        :cnpg ->
          elapsed =
            "FLOOR(EXTRACT(EPOCH FROM (timestamp - previous_timestamp)) * 1000)::double precision / 1000.0"

          rate_expr = MetricConsumers.counter_rate_sql(elapsed)

          sql = """
          WITH matched_raw AS (
            SELECT
              timestamp,
              gateway_id,
              COALESCE(agent_id, '') AS agent_id,
              series_key,
              device_id,
              metric_name,
              split_part(metric_name, '::', 1) AS base_metric,
              value,
              COALESCE(scale, 1.0) AS scale,
              COALESCE(is_delta, false) AS is_delta,
              counter_width,
              NULLIF(metadata->>'reset_anchor', '') AS reset_anchor,
              CASE
                WHEN (metadata->>'max_counter_rate_per_second') ~ '^[0-9]+(\\.[0-9]+)?$'
                  THEN (metadata->>'max_counter_rate_per_second')::double precision
                ELSE NULL
              END AS max_rate_per_second
            FROM platform.timeseries_metrics
            WHERE metric_type = 'snmp'
              AND split_part(metric_name, '::', 1) IN (#{metrics_sql})
              AND device_id = $1
              AND tags->>'interface_uid' = $2
              AND timestamp >= $3
              AND timestamp < $5
          ),
          ordered AS (
            SELECT
              *,
              LAG(value) OVER (
                PARTITION BY gateway_id, agent_id, series_key, device_id, metric_name
                ORDER BY timestamp ASC
              ) AS previous_value,
              LAG(timestamp) OVER (
                PARTITION BY gateway_id, agent_id, series_key, device_id, metric_name
                ORDER BY timestamp ASC
              ) AS previous_timestamp,
              SUM(CASE WHEN reset_anchor IS NOT NULL THEN 1 ELSE 0 END) OVER (
                PARTITION BY gateway_id, agent_id, series_key, device_id, metric_name
                ORDER BY timestamp ASC
                ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW
              ) AS anchor_grp
            FROM matched_raw
          ),
          anchored AS (
            SELECT
              *,
              MAX(reset_anchor) OVER (
                PARTITION BY gateway_id, agent_id, series_key, device_id, metric_name, anchor_grp
              ) AS known_reset_anchor
            FROM ordered
          ),
          with_prev_anchor AS (
            SELECT
              *,
              LAG(known_reset_anchor) OVER (
                PARTITION BY gateway_id, agent_id, series_key, device_id, metric_name
                ORDER BY timestamp ASC
              ) AS previous_reset_anchor
            FROM anchored
          ),
          rated AS (
            SELECT
              to_timestamp(floor(extract(epoch FROM timestamp) / 300) * 300) AT TIME ZONE 'UTC' AS bucket_ts,
              base_metric,
              CASE
                WHEN is_delta THEN
                  CASE
                    WHEN value >= 0 THEN (value * scale) / COALESCE(NULLIF(#{elapsed}, 0), 300.0)
                    ELSE NULL
                  END
                WHEN reset_anchor IS NOT NULL AND (
                  LOWER(reset_anchor) IN ('reconnect', 'gap', 'reset', 'true', '1')
                  OR (previous_reset_anchor IS NOT NULL AND reset_anchor <> previous_reset_anchor)
                ) THEN NULL
                WHEN previous_value IS NOT NULL AND timestamp > previous_timestamp AND value >= 0 AND previous_value >= 0 THEN
                  (#{rate_expr}) * scale
                ELSE NULL
              END AS rate_per_sec
            FROM with_prev_anchor
            WHERE timestamp >= $4 AND timestamp < $5
          )
          SELECT bucket_ts, base_metric, AVG(rate_per_sec) AS avg_rate
          FROM rated
          WHERE rate_per_sec IS NOT NULL
          GROUP BY bucket_ts, base_metric
          ORDER BY bucket_ts ASC
          """

          query_fn = Keyword.get(opts, :cnpg_query_fn, &Repo.query/2)
          query_fn.(sql, [device_uid, interface_uid, lookback_start, start_dt, end_dt])
      end

    with {:ok, %{rows: rows}} <- res do
      build_dual_axis_points(rows)
    end
  end

  defp build_dual_axis_points(rows) do
    rows
    |> Enum.reduce_while({:ok, %{}}, fn [ts, name, val], {:ok, acc} ->
      case parse_telemetry_datetime(ts) do
        {:ok, dt} ->
          iso = DateTime.to_iso8601(dt)
          base = PercentileCalculator.normalize_metric_name(name)
          entry = Map.put(Map.get(acc, iso, %{}), base, to_number(val))
          {:cont, {:ok, Map.put(acc, iso, entry)}}

        {:error, reason} ->
          {:halt, {:error, reason}}
      end
    end)
    |> case do
      {:ok, grouped} ->
        points =
          grouped
          |> Enum.sort_by(fn {ts, _} -> ts end)
          |> Enum.map(fn {ts, map} ->
            in_octets_s = Map.get(map, "ifHCInOctets", Map.get(map, "ifInOctets", 0.0))
            out_octets_s = Map.get(map, "ifHCOutOctets", Map.get(map, "ifOutOctets", 0.0))

            %{
              timestamp: ts,
              in_bps: round(max(in_octets_s * 8.0, 0.0)),
              out_bps: round(max(out_octets_s * 8.0, 0.0)),
              in_errors_per_sec: Float.round(max(Map.get(map, "ifInErrors", 0.0), 0.0), 4),
              out_errors_per_sec: Float.round(max(Map.get(map, "ifOutErrors", 0.0), 0.0), 4),
              in_discards_per_sec: Float.round(max(Map.get(map, "ifInDiscards", 0.0), 0.0), 4),
              out_discards_per_sec: Float.round(max(Map.get(map, "ifOutDiscards", 0.0), 0.0), 4)
            }
          end)

        {:ok, points}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp get_backbone_group(id, opts) do
    BackboneCapacityGroup
    |> Ash.Query.for_read(:by_id, %{id: id})
    |> Ash.read_one(ash_opts(opts))
    |> case do
      {:ok, nil} -> {:error, :not_found}
      {:ok, group} -> {:ok, group}
      {:error, reason} -> {:error, reason}
    end
  end

  defp existing_period(account_id, period_start, period_end, opts) do
    BillingPeriod
    |> Ash.Query.filter(
      billing_account_id == ^account_id and period_start == ^period_start and
        period_end == ^period_end
    )
    |> Ash.read_one(ash_opts(opts))
  end

  @doc "Validates that a billing period window is positive, aligned to 5-minute UTC boundaries, and completed (`period_end <= now`)."
  @spec validate_finalizable_window(DateTime.t(), DateTime.t(), DateTime.t()) ::
          :ok
          | {:error, :invalid_period_window | :unaligned_period_window | :future_period_window}
  def validate_finalizable_window(
        %DateTime{} = start_dt,
        %DateTime{} = end_dt,
        %DateTime{} = now \\ DateTime.utc_now()
      ) do
    with :ok <- validate_aligned_window(start_dt, end_dt) do
      if DateTime.after?(end_dt, now) do
        {:error, :future_period_window}
      else
        :ok
      end
    end
  end

  @doc "Validates that a billing period window is positive and aligned to 5-minute UTC boundaries."
  @spec validate_aligned_window(DateTime.t(), DateTime.t()) ::
          :ok | {:error, :invalid_period_window | :unaligned_period_window}
  def validate_aligned_window(%DateTime{} = start_dt, %DateTime{} = end_dt) do
    with :ok <- validate_positive_window(start_dt, end_dt) do
      start_us = elem(start_dt.microsecond, 0)
      end_us = elem(end_dt.microsecond, 0)
      start_s = DateTime.to_unix(start_dt, :second)
      end_s = DateTime.to_unix(end_dt, :second)

      if start_us == 0 and end_us == 0 and rem(start_s, @bucket_seconds) == 0 and
           rem(end_s, @bucket_seconds) == 0 do
        :ok
      else
        {:error, :unaligned_period_window}
      end
    end
  end

  defp validate_positive_window(%DateTime{} = start_dt, %DateTime{} = end_dt) do
    if DateTime.after?(end_dt, start_dt) do
      :ok
    else
      {:error, :invalid_period_window}
    end
  end

  defp expected_bucket_count(start_dt, end_dt) do
    div(DateTime.diff(end_dt, start_dt, :second), @bucket_seconds)
  end

  defp require_device_uid(uid) when is_binary(uid) do
    case String.trim(uid) do
      "" -> {:error, :missing_device_uid}
      trimmed -> {:ok, trimmed}
    end
  end

  defp require_device_uid(_), do: {:error, :missing_device_uid}

  defp port_key_from_map(p) do
    dev = Map.get(p, :device_uid, Map.get(p, "device_uid", ""))
    iface = Map.get(p, :interface_uid, Map.get(p, "interface_uid", ""))
    "#{dev}:#{iface}"
  end

  defp active_backend(opts) do
    case Keyword.get(opts, :backend) || Readers.backend(:metrics) do
      :starrocks -> :starrocks
      _ -> :cnpg
    end
  end

  defp ash_opts(opts) do
    opts
    |> Keyword.take([:actor, :scope])
    |> Enum.reject(fn {_k, v} -> is_nil(v) end)
  end

  defp parse_telemetry_datetime(%DateTime{} = dt), do: {:ok, dt}

  defp parse_telemetry_datetime(%NaiveDateTime{} = ndt),
    do: {:ok, DateTime.from_naive!(ndt, "Etc/UTC")}

  defp parse_telemetry_datetime(bin) when is_binary(bin) do
    trimmed = String.trim(bin)

    case DateTime.from_iso8601(trimmed) do
      {:ok, dt, _} ->
        {:ok, dt}

      _ ->
        case NaiveDateTime.from_iso8601(trimmed) do
          {:ok, ndt} -> {:ok, DateTime.from_naive!(ndt, "Etc/UTC")}
          _ -> {:error, {:invalid_timestamp, bin}}
        end
    end
  end

  defp parse_telemetry_datetime(other), do: {:error, {:invalid_timestamp, other}}

  defp iso_utc(%DateTime{} = dt), do: Calendar.strftime(dt, "%Y-%m-%d %H:%M:%S")
  defp escape_sql(str), do: String.replace(to_string(str), "'", "''")

  defp to_number(n) when is_integer(n), do: n * 1.0
  defp to_number(n) when is_float(n), do: n
  defp to_number(%Decimal{} = d), do: Decimal.to_float(d)

  defp to_number(bin) when is_binary(bin) do
    case Float.parse(bin) do
      {v, _} -> v
      :error -> 0.0
    end
  end

  defp to_number(_), do: 0.0

  defp to_non_neg_int(n) when is_integer(n), do: max(0, n)
  defp to_non_neg_int(n) when is_float(n), do: n |> max(0.0) |> round()
  defp to_non_neg_int(%Decimal{} = d), do: d |> Decimal.to_float() |> max(0.0) |> round()
  defp to_non_neg_int(bin) when is_binary(bin), do: bin |> to_number() |> max(0.0) |> round()
  defp to_non_neg_int(_), do: 0
end
