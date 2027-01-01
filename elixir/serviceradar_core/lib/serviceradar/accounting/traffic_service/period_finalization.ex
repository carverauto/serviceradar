defmodule ServiceRadar.Accounting.TrafficService.PeriodFinalization do
  @moduledoc false

  alias ServiceRadar.Accounting.BillingAccount
  alias ServiceRadar.Accounting.BillingPeriod
  alias ServiceRadar.Accounting.PercentileCalculator
  alias ServiceRadar.Accounting.PeriodCloseWorker
  alias ServiceRadar.Accounting.StatementPdf
  alias ServiceRadar.Accounting.StatementStore
  alias ServiceRadar.Accounting.TrafficService.Accounts
  alias ServiceRadar.Accounting.TrafficService.Support
  alias ServiceRadar.Accounting.TrafficService.Telemetry
  alias ServiceRadar.Analytics.StarRocks.Query, as: StarRocksQuery
  alias ServiceRadar.Repo

  @lookback_seconds PercentileCalculator.lookback_seconds()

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

    with :ok <- Support.validate_finalizable_window(period_start, period_end, now) do
      case Accounts.existing_period(account.id, period_start, period_end, opts) do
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

  defp do_finalize_period(account, period_start, period_end, opts) do
    expected_buckets = Support.expected_bucket_count(period_start, period_end)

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
           Accounts.list_prior_periods(account.id, period_start, Keyword.put(opts, :limit, 12)) do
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
        metadata: %{"backend" => Atom.to_string(Support.active_backend(opts))}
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
               |> Ash.create(Support.ash_opts(opts)) do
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
        case Accounts.existing_period(account.id, period_start, period_end, opts) do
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
    case Ash.load(account, [:port_members], Support.ash_opts(opts)) do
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
           Telemetry.fetch_port_bucket_samples(member_maps, period_start, period_end, opts),
         {:ok, series_calc} <-
           PercentileCalculator.compute(bucket_samples,
             calculation_method: account.calculation_method,
             commitment_bps: account.commitment_bps,
             member_ports: Enum.map(member_maps, &Support.port_key_from_map/1),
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
    case Support.active_backend(opts) do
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
       p95_in_bps: Support.to_non_neg_int(p95_in),
       p95_out_bps: Support.to_non_neg_int(p95_out),
       p95_billable_bps: Support.to_non_neg_int(p95_billable),
       avg_in_bps: Support.to_non_neg_int(avg_in),
       avg_out_bps: Support.to_non_neg_int(avg_out),
       max_in_bps: Support.to_non_neg_int(max_in),
       max_out_bps: Support.to_non_neg_int(max_out),
       observed_bucket_count: Support.to_non_neg_int(obs),
       incomplete_bucket_count: Support.to_non_neg_int(inc),
       total_in_bytes: Support.to_non_neg_int(in_b),
       total_out_bytes: Support.to_non_neg_int(out_b)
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
end
