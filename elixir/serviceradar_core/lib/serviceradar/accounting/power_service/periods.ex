defmodule ServiceRadar.Accounting.PowerService.Periods do
  @moduledoc false

  alias ServiceRadar.Accounting.PercentileCalculator
  alias ServiceRadar.Accounting.PeriodCloseWorker
  alias ServiceRadar.Accounting.PowerBillingAccount
  alias ServiceRadar.Accounting.PowerBillingPeriod
  alias ServiceRadar.Accounting.PowerService.Aggregation
  alias ServiceRadar.Accounting.PowerService.Support
  alias ServiceRadar.Accounting.PowerService.TopologyAndAccounts
  alias ServiceRadar.Accounting.StatementPdf
  alias ServiceRadar.Accounting.StatementStore
  alias ServiceRadar.Accounting.TrafficService
  alias ServiceRadar.Analytics.StarRocks.Env, as: StarRocksEnv
  alias ServiceRadar.Analytics.StarRocks.Query, as: StarRocksQuery
  alias ServiceRadar.Repo

  @bucket_seconds PercentileCalculator.bucket_seconds()
  @energy_lookback_hours 24

  @doc """
  Finalizes a power billing period into an immutable `platform.power_billing_periods`
  snapshot and persists its deterministic vector-chart PDF statement atomically
  in one transaction. Idempotent for an already-closed window.
  """
  @spec finalize_period(PowerBillingAccount.t(), DateTime.t(), DateTime.t(), keyword()) ::
          {:ok, PowerBillingPeriod.t()} | {:error, term()}
  def finalize_period(
        %PowerBillingAccount{} = account,
        %DateTime{} = period_start,
        %DateTime{} = period_end,
        opts \\ []
      ) do
    now = Keyword.get(opts, :now, DateTime.utc_now())

    with :ok <- TrafficService.validate_finalizable_window(period_start, period_end, now) do
      case TopologyAndAccounts.existing_period(account.id, period_start, period_end, opts) do
        {:ok, %PowerBillingPeriod{status: "closed"} = existing} ->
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
    expected = div(DateTime.diff(period_end, period_start, :second), @bucket_seconds)

    with {:ok, samples, phase_currents} <-
           resolve_power_billing_inputs(account, period_start, period_end, opts),
         {:ok, prior_periods} <-
           TopologyAndAccounts.list_prior_periods(
             account.id,
             period_start,
             Keyword.put(opts, :limit, 12)
           ) do
      calc =
        Aggregation.compute_power_period(samples, account.commitment_kw,
          kwh_rate: account.kwh_rate,
          demand_kw_rate: account.demand_kw_rate,
          expected_bucket_count: expected,
          phase_currents: phase_currents
        )

      period_label = "#{DateTime.to_date(period_start)} to #{DateTime.to_date(period_end)}"

      history_rows =
        prior_periods
        |> Enum.reverse()
        |> Enum.map(fn p ->
          %{
            label: Date.to_iso8601(DateTime.to_date(p.period_start)),
            total_kwh: p.total_kwh
          }
        end)
        |> Kernel.++([
          %{
            label: Date.to_iso8601(DateTime.to_date(period_start)),
            total_kwh: calc.total_kwh
          }
        ])

      {pdf_bytes, sha256} =
        StatementPdf.render_power_statement(%{
          account_name: account.name,
          customer_name: account.customer_name,
          scope_kind: account.scope_kind,
          scope_ref: account.scope_ref,
          period_label: period_label,
          total_kwh: calc.total_kwh,
          peak_kw: calc.peak_kw,
          avg_kw: calc.avg_kw,
          commitment_kw: calc.commitment_kw,
          overage_kw: calc.overage_kw,
          phase_imbalance_pct: calc.phase_imbalance_pct,
          observed_bucket_count: calc.observed_bucket_count,
          expected_bucket_count: calc.expected_bucket_count,
          series: calc.series,
          history: history_rows
        })

      artifact_ref =
        "accounting/power/#{account.id}/#{DateTime.to_unix(period_start, :microsecond)}-#{DateTime.to_unix(period_end, :microsecond)}.pdf"

      now = Keyword.get(opts, :now, DateTime.utc_now())

      attrs =
        calc
        |> Map.delete(:series)
        |> Map.merge(%{
          power_billing_account_id: account.id,
          period_start: period_start,
          period_end: period_end,
          status: "closed",
          statement_artifact_ref: artifact_ref,
          statement_sha256: sha256,
          closed_at: now,
          metadata: %{"backend" => Atom.to_string(Support.active_backend(opts))}
        })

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
                 metadata: %{
                   "power_billing_account_id" => account.id,
                   "period_label" => period_label
                 }
               ),
             {:ok, period} <-
               PowerBillingPeriod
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
        case TopologyAndAccounts.existing_period(account.id, period_start, period_end, opts) do
          {:ok, %PowerBillingPeriod{status: "closed"} = existing} ->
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

      case PeriodCloseWorker.enqueue_email_dispatch("power", period.id, oban_opts) do
        {:ok, _job} -> :ok
        {:error, reason} -> {:error, reason}
      end
    else
      :ok
    end
  end

  defp resolve_power_billing_inputs(account, period_start, period_end, opts) do
    with {:ok, device_uids} <- resolve_target_devices(account, opts) do
      fetch_power_billing_telemetry(device_uids, period_start, period_end, opts)
    end
  end

  defp resolve_target_devices(%PowerBillingAccount{target_device_uids: uids} = account, opts) do
    explicit_uids =
      if is_list(uids) do
        uids
        |> Enum.filter(&is_binary/1)
        |> Enum.map(&String.trim/1)
        |> Enum.reject(&(&1 == ""))
        |> Enum.uniq()
      else
        []
      end

    if explicit_uids == [] do
      resolve_target_devices_from_topology(account.scope_ref, opts)
    else
      {:ok, explicit_uids}
    end
  end

  defp resolve_target_devices_from_topology(scope_ref, opts) do
    with {:ok, edges} <- TopologyAndAccounts.list_topology_edges(opts) do
      uids =
        edges
        |> Enum.filter(fn e ->
          e.source_uid == scope_ref or e.target_uid == scope_ref or e.feed == scope_ref or
            e.source_label == scope_ref or e.target_label == scope_ref
        end)
        |> Enum.flat_map(fn e -> [e.source_uid, e.target_uid] end)
        |> Enum.uniq()

      if uids == [] do
        {:error, :no_target_devices}
      else
        {:ok, uids}
      end
    end
  end

  defp fetch_power_billing_telemetry(device_uids, start_dt, end_dt, opts) do
    lookback_start = DateTime.shift(start_dt, hour: -@energy_lookback_hours)

    res =
      case Support.active_backend(opts) do
        :starrocks ->
          quoted = Enum.map_join(device_uids, ", ", &"'#{Support.escape_sql(&1)}'")

          sql = """
          SELECT `timestamp`, device_id, metric_name, value, unit, metadata, tags, COALESCE(scale, 1.0) AS scale
          FROM #{StarRocksEnv.table("timeseries_metrics")}
          WHERE metric_type = 'snmp'
            AND device_id IN (#{quoted})
            AND get_json_string(metadata, '$.telemetry_class') = 'power'
            AND `timestamp` >= '#{Support.iso_utc(lookback_start)}'
            AND `timestamp` <= '#{Support.iso_utc(end_dt)}'
          ORDER BY `timestamp` ASC
          """

          query_fn = Keyword.get(opts, :starrocks_query_fn, &StarRocksQuery.execute/1)
          query_fn.(sql)

        :cnpg ->
          sql = """
          SELECT timestamp, device_id, metric_name, value, unit, metadata, tags, COALESCE(scale, 1.0) AS scale
          FROM platform.timeseries_metrics
          WHERE metric_type = 'snmp'
            AND device_id = ANY($1)
            AND metadata->>'telemetry_class' = 'power'
            AND timestamp >= $2
            AND timestamp <= $3
          ORDER BY timestamp ASC
          """

          query_fn = Keyword.get(opts, :cnpg_query_fn, &Repo.query/2)
          query_fn.(sql, [device_uids, lookback_start, end_dt])
      end

    with {:ok, %{rows: rows}} <- res do
      Aggregation.parse_power_billing_rows(rows, start_dt, end_dt)
    end
  end
end
