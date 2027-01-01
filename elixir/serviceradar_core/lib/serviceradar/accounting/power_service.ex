defmodule ServiceRadar.Accounting.PowerService do
  @moduledoc """
  Shared API-first domain service for datacenter power topology chains
  (`utility_meter -> ups -> ats -> busway -> rpp -> pdu -> rack_outlet -> device`),
  3-phase UPS/PDU device power telemetry overviews, phase imbalance, and
  kWh energy / peak kW demand billing accounts & periods.
  """

  alias ServiceRadar.Accounting.PercentileCalculator
  alias ServiceRadar.Accounting.PeriodCloseWorker
  alias ServiceRadar.Accounting.PowerBillingAccount
  alias ServiceRadar.Accounting.PowerBillingPeriod
  alias ServiceRadar.Accounting.PowerTopologyEdge
  alias ServiceRadar.Accounting.StatementPdf
  alias ServiceRadar.Accounting.StatementStore
  alias ServiceRadar.Accounting.TrafficService
  alias ServiceRadar.Analytics.StarRocks.Env, as: StarRocksEnv
  alias ServiceRadar.Analytics.StarRocks.Query, as: StarRocksQuery
  alias ServiceRadar.Analytics.StarRocks.Readers
  alias ServiceRadar.Repo

  require Ash.Query

  @bucket_seconds PercentileCalculator.bucket_seconds()
  @energy_lookback_hours 24

  @doc "Lists all power topology edges."
  @spec list_topology_edges(keyword()) :: {:ok, [PowerTopologyEdge.t()]} | {:error, term()}
  def list_topology_edges(opts \\ []) do
    PowerTopologyEdge
    |> Ash.Query.sort(source_kind: :asc, source_uid: :asc, target_uid: :asc)
    |> Ash.read(ash_opts(opts))
  end

  @doc "Fetches a power topology edge by ID."
  @spec get_topology_edge(String.t(), keyword()) ::
          {:ok, PowerTopologyEdge.t()} | {:error, term()}
  def get_topology_edge(id, opts \\ []) do
    PowerTopologyEdge
    |> Ash.Query.for_read(:by_id, %{id: id})
    |> Ash.read_one(ash_opts(opts))
    |> case do
      {:ok, nil} -> {:error, :not_found}
      {:ok, edge} -> {:ok, edge}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc "Creates a power topology edge."
  @spec create_topology_edge(map(), keyword()) ::
          {:ok, PowerTopologyEdge.t()} | {:error, term()}
  def create_topology_edge(attrs, opts \\ []) do
    PowerTopologyEdge
    |> Ash.Changeset.for_create(:create, attrs)
    |> Ash.create(ash_opts(opts))
  end

  @doc "Updates a power topology edge."
  @spec update_topology_edge(PowerTopologyEdge.t(), map(), keyword()) ::
          {:ok, PowerTopologyEdge.t()} | {:error, term()}
  def update_topology_edge(edge, attrs, opts \\ []) do
    edge
    |> Ash.Changeset.for_update(:update, attrs)
    |> Ash.update(ash_opts(opts))
  end

  @doc "Deletes a power topology edge by ID."
  @spec delete_topology_edge(String.t(), keyword()) :: :ok | {:error, term()}
  def delete_topology_edge(id, opts \\ []) do
    with {:ok, edge} <- get_topology_edge(id, opts) do
      Ash.destroy(edge, ash_opts(opts))
    end
  end

  @doc "Builds a nodes + edges graph structure for the Datacentre Power NetMap."
  @spec topology_graph(keyword()) :: {:ok, map()} | {:error, term()}
  def topology_graph(opts \\ []) do
    with {:ok, edges} <- list_topology_edges(opts) do
      nodes =
        edges
        |> Enum.flat_map(fn e ->
          [
            %{uid: e.source_uid, kind: e.source_kind, label: e.source_label || e.source_uid},
            %{uid: e.target_uid, kind: e.target_kind, label: e.target_label || e.target_uid}
          ]
        end)
        |> Enum.uniq_by(& &1.uid)

      {:ok,
       %{
         nodes: nodes,
         edges:
           Enum.map(edges, fn e ->
             %{
               id: e.id,
               source_uid: e.source_uid,
               source_kind: e.source_kind,
               source_label: e.source_label,
               target_uid: e.target_uid,
               target_kind: e.target_kind,
               target_label: e.target_label,
               phase: e.phase,
               feed: e.feed,
               rated_kw: e.rated_kw,
               rated_amps: e.rated_amps
             }
           end)
       }}
    end
  end

  @doc "Lists all power billing accounts."
  @spec list_billing_accounts(keyword()) :: {:ok, [PowerBillingAccount.t()]} | {:error, term()}
  def list_billing_accounts(opts \\ []) do
    PowerBillingAccount
    |> Ash.Query.sort(name: :asc)
    |> Ash.read(ash_opts(opts))
  end

  @doc "Fetches a power billing account by ID."
  @spec get_billing_account(String.t(), keyword()) ::
          {:ok, PowerBillingAccount.t()} | {:error, term()}
  def get_billing_account(id, opts \\ []) do
    PowerBillingAccount
    |> Ash.Query.for_read(:by_id, %{id: id})
    |> Ash.read_one(ash_opts(opts))
    |> case do
      {:ok, nil} -> {:error, :not_found}
      {:ok, account} -> {:ok, account}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc "Creates a power billing account."
  @spec create_billing_account(map(), keyword()) ::
          {:ok, PowerBillingAccount.t()} | {:error, term()}
  def create_billing_account(attrs, opts \\ []) do
    PowerBillingAccount
    |> Ash.Changeset.for_create(:create, attrs)
    |> Ash.create(ash_opts(opts))
  end

  @doc "Updates a power billing account."
  @spec update_billing_account(PowerBillingAccount.t(), map(), keyword()) ::
          {:ok, PowerBillingAccount.t()} | {:error, term()}
  def update_billing_account(account, attrs, opts \\ []) do
    account
    |> Ash.Changeset.for_update(:update, attrs)
    |> Ash.update(ash_opts(opts))
  end

  @doc "Lists power billing periods for an account."
  @spec list_periods(String.t(), keyword()) :: {:ok, [PowerBillingPeriod.t()]} | {:error, term()}
  def list_periods(account_id, opts \\ []) do
    limit = opts |> Keyword.get(:limit, 13) |> min(120) |> max(1)

    PowerBillingPeriod
    |> Ash.Query.for_read(:by_account, %{power_billing_account_id: account_id})
    |> Ash.Query.limit(limit)
    |> Ash.read(ash_opts(opts))
  end

  @doc "Lists up to `limit` power periods strictly preceding `before_start`."
  @spec list_prior_periods(String.t(), DateTime.t(), keyword()) ::
          {:ok, [PowerBillingPeriod.t()]} | {:error, term()}
  def list_prior_periods(account_id, %DateTime{} = before_start, opts \\ []) do
    limit = opts |> Keyword.get(:limit, 12) |> min(120) |> max(1)

    PowerBillingPeriod
    |> Ash.Query.for_read(:by_account, %{power_billing_account_id: account_id})
    |> Ash.Query.filter(period_start < ^before_start)
    |> Ash.Query.limit(limit)
    |> Ash.read(ash_opts(opts))
  end

  @doc "Lists current + 12 prior power billing periods comparison payload."
  @spec twelve_period_comparison(String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def twelve_period_comparison(account_id, opts \\ []) do
    with {:ok, periods} <- list_periods(account_id, Keyword.put(opts, :limit, 13)) do
      ordered = Enum.reverse(periods)
      current = List.last(ordered)
      prior = if ordered == [], do: [], else: Enum.drop(ordered, -1)

      total_kwh =
        Enum.reduce(ordered, Decimal.new("0"), fn p, acc -> Decimal.add(acc, p.total_kwh) end)

      max_peak_kw =
        ordered
        |> Enum.map(& &1.peak_kw)
        |> Enum.reduce(Decimal.new("0"), fn kw, acc ->
          if Decimal.gt?(kw, acc), do: kw, else: acc
        end)

      {:ok,
       %{
         power_billing_account_id: account_id,
         current_period: current,
         prior_periods: prior,
         periods: ordered,
         total_kwh: total_kwh,
         max_peak_kw: max_peak_kw
       }}
    end
  end

  @doc "Fetches a power billing period by ID."
  @spec get_period(String.t(), keyword()) :: {:ok, PowerBillingPeriod.t()} | {:error, term()}
  def get_period(id, opts \\ []) do
    PowerBillingPeriod
    |> Ash.Query.for_read(:by_id, %{id: id})
    |> Ash.read_one(ash_opts(opts))
    |> case do
      {:ok, nil} -> {:error, :not_found}
      {:ok, period} -> {:ok, period}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Returns structured 3-phase UPS/PDU power overview for `device_uid` read from
  the active telemetry backend (StarRocks when enabled, CNPG otherwise).
  """
  @spec device_power_overview(String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def device_power_overview(device_uid, opts \\ []) when is_binary(device_uid) do
    with {:ok, readings} <- fetch_latest_power_readings(device_uid, opts) do
      input_phases = group_phase_metrics(readings, ["input"])
      output_phases = group_phase_metrics(readings, ["output", "pdu_phase"])
      bypass_phases = group_phase_metrics(readings, ["bypass"])
      battery = summarize_subsystem(readings, "battery")
      dc_bus = summarize_subsystem(readings, "dc_bus")
      rectifier = summarize_subsystem(readings, "rectifier")
      inverter = summarize_subsystem(readings, "inverter")

      output_phase_currents =
        output_phases
        |> Enum.filter(&(&1.phase in ["A", "B", "C"]))
        |> Enum.map(&Map.get(&1, :current_a))
        |> Enum.filter(&is_number/1)

      phase_currents =
        if length(output_phase_currents) >= 2 do
          output_phase_currents
        else
          input_phases
          |> Enum.filter(&(&1.phase in ["A", "B", "C"]))
          |> Enum.map(&Map.get(&1, :current_a))
          |> Enum.filter(&is_number/1)
        end

      imbalance = PercentileCalculator.phase_imbalance_pct(phase_currents)

      {:ok,
       %{
         device_uid: device_uid,
         backend: Atom.to_string(active_backend(opts)),
         input_phases: input_phases,
         rectifier: rectifier,
         dc_bus: dc_bus,
         inverter: inverter,
         bypass_phases: bypass_phases,
         battery: battery,
         output_phases: output_phases,
         phase_imbalance_pct: imbalance
       }}
    end
  end

  @doc """
  Aggregates kWh energy, peak kW demand, and phase imbalance from 5-minute
  power samples.

  Within each bucket, demand derived from cumulative energy readings is
  weighted by the seconds each interval covers. This keeps short intervals
  from skewing peak demand when polls are unevenly spaced. Direct kW polls
  use the arithmetic mean per meter. The bucket sums demand across meters
  and uses each meter's energy deltas when available, otherwise estimating
  energy from its mean demand over five minutes.
  """
  @spec compute_power_period([map()], Decimal.t() | number(), keyword()) :: map()
  def compute_power_period(samples, commitment_kw, opts \\ []) when is_list(samples) do
    kwh_rate = to_decimal(Keyword.get(opts, :kwh_rate, 0))
    demand_rate = to_decimal(Keyword.get(opts, :demand_kw_rate, 0))
    commit_dec = to_decimal(commitment_kw)
    phase_currents = Keyword.get(opts, :phase_currents, [])

    buckets =
      samples
      |> Enum.group_by(fn s ->
        unix = to_unix(Map.get(s, :timestamp))
        div(unix, @bucket_seconds) * @bucket_seconds
      end)
      |> Enum.sort_by(fn {ts, _} -> ts end)
      |> Enum.map(fn {ts, rows} ->
        meter_groups =
          Enum.group_by(rows, fn r ->
            Map.get(r, :meter_key) || Map.get(r, :device_id) || "default"
          end)

        {kw_sum, total_bucket_kwh} =
          Enum.reduce(meter_groups, {0.0, 0.0}, fn {_meter, meter_rows}, {acc_kw, acc_kwh} ->
            weighted_rows =
              Enum.filter(meter_rows, fn r ->
                is_number(Map.get(r, :kw)) and
                  is_number(Map.get(r, :duration_seconds)) and
                  to_float(Map.get(r, :duration_seconds)) > 0.0
              end)

            kw_vals =
              meter_rows
              |> Enum.filter(&is_number(Map.get(&1, :kw)))
              |> Enum.map(&max(to_float(Map.get(&1, :kw)), 0.0))

            kwh_vals =
              meter_rows
              |> Enum.filter(&is_number(Map.get(&1, :kwh_delta)))
              |> Enum.map(&max(to_float(Map.get(&1, :kwh_delta)), 0.0))

            meter_kw =
              cond do
                weighted_rows != [] ->
                  {weighted_sum, total_dur} =
                    Enum.reduce(weighted_rows, {0.0, 0.0}, fn r, {acc_w, acc_d} ->
                      dur = to_float(Map.get(r, :duration_seconds))
                      kw = max(to_float(Map.get(r, :kw)), 0.0)
                      {acc_w + kw * dur, acc_d + dur}
                    end)

                  if total_dur > 0.0, do: weighted_sum / total_dur, else: 0.0

                kw_vals != [] ->
                  Enum.sum(kw_vals) / length(kw_vals)

                kwh_vals != [] ->
                  Enum.sum(kwh_vals) * (3600.0 / @bucket_seconds)

                true ->
                  0.0
              end

            meter_kwh =
              if kwh_vals == [] do
                meter_kw * (@bucket_seconds / 3600.0)
              else
                Enum.sum(kwh_vals)
              end

            {acc_kw + meter_kw, acc_kwh + meter_kwh}
          end)

        %{
          bucket_start: ts,
          timestamp: ts |> DateTime.from_unix!() |> DateTime.to_iso8601(),
          kw_f: kw_sum,
          kwh_f: total_bucket_kwh,
          kw: Float.round(kw_sum, 3)
        }
      end)

    kw_values = Enum.map(buckets, & &1.kw_f)
    peak_kw = if kw_values == [], do: 0.0, else: Enum.max(kw_values)
    avg_kw = if kw_values == [], do: 0.0, else: Enum.sum(kw_values) / length(kw_values)
    total_kwh = Enum.reduce(buckets, 0.0, fn b, acc -> acc + b.kwh_f end)

    peak_dec = Decimal.from_float(Float.round(peak_kw, 3))
    avg_dec = Decimal.from_float(Float.round(avg_kw, 3))
    kwh_dec = Decimal.from_float(Float.round(total_kwh, 4))

    overage_dec =
      if Decimal.gt?(peak_dec, commit_dec),
        do: Decimal.sub(peak_dec, commit_dec),
        else: Decimal.new("0")

    imbalance = Decimal.from_float(PercentileCalculator.phase_imbalance_pct(phase_currents))

    energy_cost = Decimal.mult(kwh_dec, kwh_rate)
    demand_cost = Decimal.mult(peak_dec, demand_rate)
    estimated = Decimal.round(Decimal.add(energy_cost, demand_cost), 4)

    observed = length(buckets)
    expected = max(observed, Keyword.get(opts, :expected_bucket_count, observed))

    %{
      total_kwh: kwh_dec,
      peak_kw: peak_dec,
      avg_kw: avg_dec,
      commitment_kw: commit_dec,
      overage_kw: overage_dec,
      phase_imbalance_pct: imbalance,
      estimated_amount: estimated,
      observed_bucket_count: observed,
      expected_bucket_count: expected,
      series: Enum.map(buckets, &Map.drop(&1, [:kw_f, :kwh_f]))
    }
  end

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
      case existing_period(account.id, period_start, period_end, opts) do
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
           list_prior_periods(account.id, period_start, Keyword.put(opts, :limit, 12)) do
      calc =
        compute_power_period(samples, account.commitment_kw,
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
          metadata: %{"backend" => Atom.to_string(active_backend(opts))}
        })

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
            {:ok, %PowerBillingPeriod{status: "closed"} = existing} ->
              with :ok <- maybe_enqueue_auto_email(account, existing, opts) do
                {:ok, existing}
              end

            _ ->
              {:error, reason}
          end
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
    with {:ok, edges} <- list_topology_edges(opts) do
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
      case active_backend(opts) do
        :starrocks ->
          quoted = Enum.map_join(device_uids, ", ", &"'#{escape_sql(&1)}'")

          sql = """
          SELECT `timestamp`, device_id, metric_name, value, unit, metadata, tags, COALESCE(scale, 1.0) AS scale
          FROM #{StarRocksEnv.table("timeseries_metrics")}
          WHERE metric_type = 'snmp'
            AND device_id IN (#{quoted})
            AND get_json_string(metadata, '$.telemetry_class') = 'power'
            AND `timestamp` >= '#{iso_utc(lookback_start)}'
            AND `timestamp` <= '#{iso_utc(end_dt)}'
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
      parse_power_billing_rows(rows, start_dt, end_dt)
    end
  end

  defp parse_power_billing_rows(rows, start_dt, end_dt) do
    start_us = DateTime.to_unix(start_dt, :microsecond)
    end_us = DateTime.to_unix(end_dt, :microsecond)

    rows
    |> Enum.reduce_while({:ok, [], [], %{}}, fn row,
                                                {:ok, power_obs, energy_rows, latest_currents} ->
      [ts, device_id, metric_name, val, unit, meta_raw, tags_raw, scale] = row

      case parse_telemetry_datetime(ts) do
        {:ok, dt} ->
          dt_us = DateTime.to_unix(dt, :microsecond)
          in_window? = dt_us >= start_us and dt_us < end_us
          meta = merge_meta(meta_raw, tags_raw)
          scaled_val = normalize_power_value(val, scale, meta)
          norm_name = String.downcase(PercentileCalculator.normalize_metric_name(metric_name))
          norm_unit = String.downcase(to_string(Map.get(meta, "power_unit") || unit || ""))
          phase = Map.get(meta, "power_phase") || "total"
          subsystem = Map.get(meta, "power_subsystem")
          meter_scope = extract_meter_scope(meta, norm_name, phase)

          latest_currents =
            if in_window? and (String.contains?(norm_name, "current") or norm_unit == "a") and
                 subsystem in ["output", "pdu_phase", nil] and phase in ["A", "B", "C"] do
              Map.put(latest_currents, {device_id, meter_scope, phase}, scaled_val)
            else
              latest_currents
            end

          cond do
            energy_metric?(norm_name, norm_unit) and dt_us <= end_us ->
              kwh_val =
                if norm_unit == "wh" and not String.contains?(norm_name, "kwh"),
                  do: scaled_val / 1000.0,
                  else: scaled_val

              entry = %{
                timestamp: dt,
                device_id: device_id,
                meter_scope: meter_scope,
                metric_name: norm_name,
                subsystem: subsystem,
                phase: phase,
                meter_key: "#{device_id}:#{meter_scope}:#{norm_name}:#{phase}",
                kwh: kwh_val
              }

              {:cont, {:ok, power_obs, [entry | energy_rows], latest_currents}}

            in_window? and active_power_metric?(norm_name, norm_unit) ->
              kw = to_kw(scaled_val, norm_name, norm_unit)
              bucket_ts = div(DateTime.to_unix(dt, :second), @bucket_seconds) * @bucket_seconds

              obs = %{
                timestamp: dt,
                bucket_ts: bucket_ts,
                device_id: device_id,
                meter_scope: meter_scope,
                metric_name: norm_name,
                subsystem: subsystem,
                phase: phase,
                meter_key: "#{device_id}:#{meter_scope}:#{norm_name}:#{phase}",
                kw: kw
              }

              {:cont, {:ok, [obs | power_obs], energy_rows, latest_currents}}

            true ->
              {:cont, {:ok, power_obs, energy_rows, latest_currents}}
          end

        {:error, reason} ->
          {:halt, {:error, reason}}
      end
    end)
    |> case do
      {:ok, power_obs, energy_rows, latest_currents} ->
        canonical_power = select_canonical_power_observations(power_obs)

        covered_meter_buckets =
          MapSet.new(canonical_power, fn s -> {s.device_id, s.meter_scope, s.bucket_ts} end)

        energy_fallback_samples =
          energy_rows
          |> select_canonical_energy_rows()
          |> derive_energy_delta_samples(start_dt, end_dt)
          |> Enum.reject(
            &MapSet.member?(covered_meter_buckets, {&1.device_id, &1.meter_scope, &1.bucket_ts})
          )

        phase_currents =
          latest_currents
          |> Enum.group_by(fn {{_dev, _scope, phase}, _amps} -> phase end, fn {_, amps} ->
            amps
          end)
          |> Enum.sort_by(fn {phase, _} -> phase end)
          |> Enum.map(fn {_phase, amps} -> Enum.sum(amps) end)

        {:ok, canonical_power ++ energy_fallback_samples, phase_currents}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp extract_meter_scope(meta, norm_name, phase) do
    oid_index =
      (Map.get(meta, "oid_index") || "")
      |> to_string()
      |> String.trim()
      |> String.trim_leading(".")

    vendor = String.downcase(to_string(Map.get(meta, "power_vendor") || ""))
    parts = if oid_index == "", do: [], else: String.split(oid_index, ".", trim: true)

    cond do
      parts == [] ->
        "default"

      (vendor == "raritan" or String.contains?(norm_name, "measurementsinlet")) and
          length(parts) >= 2 ->
        "#{Enum.at(parts, 0)}.#{Enum.at(parts, 1)}"

      vendor == "vertiv" ->
        hd(parts)

      length(parts) == 1 and phase in ["A", "B", "C"] ->
        "default"

      length(parts) == 1 ->
        single = hd(parts)
        if single in ["0", "1"], do: "default", else: single

      phase in ["A", "B", "C"] ->
        parts |> Enum.drop(-1) |> Enum.join(".")

      true ->
        Enum.join(parts, ".")
    end
  end

  defp select_canonical_power_observations([]), do: []

  defp select_canonical_power_observations(observations) do
    observations
    |> Enum.group_by(fn o -> {o.device_id, o.meter_scope, o.bucket_ts} end)
    |> Enum.flat_map(fn {_key, group} -> select_single_representation(group) end)
  end

  defp select_canonical_energy_rows([]), do: []

  defp select_canonical_energy_rows(rows) do
    rows
    |> Enum.group_by(fn r -> {r.device_id, r.meter_scope} end)
    |> Enum.flat_map(fn {_key, group} -> select_single_representation(group) end)
  end

  defp select_single_representation(rows) do
    min_tier = rows |> Enum.map(&subsystem_tier(&1.subsystem)) |> Enum.min()
    tier_rows = Enum.filter(rows, &(subsystem_tier(&1.subsystem) == min_tier))
    min_granularity = tier_rows |> Enum.map(&phase_granularity(&1.phase)) |> Enum.min()
    gran_rows = Enum.filter(tier_rows, &(phase_granularity(&1.phase) == min_granularity))
    chosen_metric = gran_rows |> Enum.map(& &1.metric_name) |> Enum.min()
    Enum.filter(gran_rows, &(&1.metric_name == chosen_metric))
  end

  defp subsystem_tier("output"), do: 1
  defp subsystem_tier("pdu_phase"), do: 1
  defp subsystem_tier(nil), do: 1
  defp subsystem_tier("input"), do: 2
  defp subsystem_tier("bypass"), do: 3
  defp subsystem_tier(_), do: 4

  defp phase_granularity("total"), do: 1
  defp phase_granularity(nil), do: 1
  defp phase_granularity(_), do: 2

  defp derive_energy_delta_samples([], _start_dt, _end_dt), do: []

  defp derive_energy_delta_samples(rows, start_dt, end_dt) do
    start_unix = DateTime.to_unix(start_dt, :second)
    end_unix = DateTime.to_unix(end_dt, :second)
    bucket_us = @bucket_seconds * 1_000_000

    rows
    |> Enum.group_by(& &1.meter_key)
    |> Enum.flat_map(fn {_meter_key, meter_rows} ->
      meter_rows
      |> Enum.sort_by(&DateTime.to_unix(&1.timestamp, :microsecond))
      |> Enum.chunk_every(2, 1, :discard)
      |> Enum.flat_map(fn [prev, cur] ->
        prev_us = DateTime.to_unix(prev.timestamp, :microsecond)
        cur_us = DateTime.to_unix(cur.timestamp, :microsecond)
        elapsed_us = cur_us - prev_us
        delta_kwh = cur.kwh - prev.kwh

        if elapsed_us > 0 and delta_kwh >= 0.0 do
          elapsed_s = elapsed_us / 1_000_000.0
          avg_kw = delta_kwh * (3600.0 / elapsed_s)
          first_b = max(start_unix, Integer.floor_div(prev_us, bucket_us) * @bucket_seconds)

          last_b =
            min(
              end_unix - @bucket_seconds,
              Integer.floor_div(cur_us - 1, bucket_us) * @bucket_seconds
            )

          if first_b <= last_b do
            first_b
            |> Stream.iterate(&(&1 + @bucket_seconds))
            |> Enum.take_while(&(&1 <= last_b))
            |> Enum.flat_map(fn b ->
              b_start_us = b * 1_000_000
              b_end_us = (b + @bucket_seconds) * 1_000_000
              overlap_us = min(cur_us, b_end_us) - max(prev_us, b_start_us)

              if overlap_us > 0 do
                [
                  %{
                    timestamp: DateTime.from_unix!(b),
                    bucket_ts: b,
                    device_id: cur.device_id,
                    meter_scope: cur.meter_scope,
                    meter_key: cur.meter_key,
                    kw: avg_kw,
                    kwh_delta: delta_kwh * (overlap_us / elapsed_us),
                    duration_seconds: overlap_us / 1_000_000.0
                  }
                ]
              else
                []
              end
            end)
          else
            []
          end
        else
          []
        end
      end)
    end)
  end

  defp fetch_latest_power_readings(device_uid, opts) do
    res =
      case active_backend(opts) do
        :starrocks ->
          sql = """
          SELECT metric_name, value, unit, metadata, tags, `timestamp`, COALESCE(scale, 1.0) AS scale
          FROM #{StarRocksEnv.table("timeseries_metrics")}
          WHERE metric_type = 'snmp'
            AND device_id = '#{escape_sql(device_uid)}'
            AND get_json_string(metadata, '$.telemetry_class') = 'power'
          ORDER BY `timestamp` DESC
          LIMIT 250
          """

          query_fn = Keyword.get(opts, :starrocks_query_fn, &StarRocksQuery.execute/1)
          query_fn.(sql)

        :cnpg ->
          sql = """
          SELECT metric_name, value, unit, metadata, tags, timestamp, COALESCE(scale, 1.0) AS scale
          FROM platform.timeseries_metrics
          WHERE metric_type = 'snmp'
            AND device_id = $1
            AND metadata->>'telemetry_class' = 'power'
          ORDER BY timestamp DESC
          LIMIT 250
          """

          query_fn = Keyword.get(opts, :cnpg_query_fn, &Repo.query/2)
          query_fn.(sql, [device_uid])
      end

    with {:ok, %{rows: rows}} <- res do
      rows
      |> Enum.reduce_while({:ok, []}, fn row, {:ok, acc} ->
        {name, val, unit, meta, tags, ts, scale} =
          case row do
            [n, v, u, m, t, ts_val, sc] -> {n, v, u, m, t, ts_val, sc}
            [n, v, u, m, t, ts_val] -> {n, v, u, m, t, ts_val, 1.0}
          end

        case parse_telemetry_datetime(ts) do
          {:ok, dt} ->
            reading = %{
              metric_name: name,
              value: to_float(val),
              scale: parse_scale(scale),
              unit: unit,
              metadata: merge_meta(meta, tags),
              timestamp: dt
            }

            {:cont, {:ok, [reading | acc]}}

          {:error, reason} ->
            {:halt, {:error, reason}}
        end
      end)
      |> case do
        {:ok, list} -> {:ok, Enum.reverse(list)}
        {:error, reason} -> {:error, reason}
      end
    end
  end

  defp group_phase_metrics(readings, subsystems) when is_list(subsystems) do
    readings
    |> Enum.filter(fn r ->
      sub = get_in(r, [:metadata, "power_subsystem"])
      name = String.downcase(to_string(Map.get(r, :metric_name, "")))

      sub in subsystems or
        (is_nil(sub) and Enum.any?(subsystems, &String.contains?(name, &1)))
    end)
    |> Enum.sort_by(fn r ->
      ts_us =
        case Map.get(r, :timestamp) do
          %DateTime{} = dt -> DateTime.to_unix(dt, :microsecond)
          _ -> 0
        end

      norm_name =
        r
        |> Map.get(:metric_name, "")
        |> to_string()
        |> PercentileCalculator.normalize_metric_name()
        |> String.downcase()

      {-ts_us, norm_name}
    end)
    |> Enum.reduce(%{}, fn item, latest_by_sensor ->
      meta = Map.get(item, :metadata) || %{}
      phase = Map.get(meta, "power_phase") || "total"

      norm_name =
        item
        |> Map.get(:metric_name, "")
        |> to_string()
        |> PercentileCalculator.normalize_metric_name()
        |> String.downcase()

      unit =
        String.downcase(to_string(Map.get(meta, "power_unit") || Map.get(item, :unit) || ""))

      val = normalize_power_value(Map.get(item, :value, 0), Map.get(item, :scale), meta)
      meter_scope = extract_meter_scope(meta, norm_name, phase)

      case classify_overview_metric(norm_name, unit, val) do
        {kind, normalized_val} ->
          Map.put_new(latest_by_sensor, {phase, meter_scope, kind}, normalized_val)

        nil ->
          latest_by_sensor
      end
    end)
    |> Enum.group_by(
      fn {{phase, _meter_scope, _kind}, _val} -> phase end,
      fn {{_phase, _meter_scope, kind}, val} -> {kind, val} end
    )
    |> Enum.sort_by(fn {phase, _} -> phase end)
    |> Enum.map(fn {phase, entries} ->
      entries
      |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
      |> Enum.reduce(%{phase: phase}, fn {kind, vals}, acc ->
        apply_phase_metric_aggregate(acc, kind, vals)
      end)
    end)
  end

  defp classify_overview_metric(name, unit, val) do
    cond do
      String.contains?(name, "voltage") or unit == "v" ->
        {:voltage_v, val}

      String.contains?(name, "current") or unit == "a" ->
        {:current_a, val}

      String.contains?(name, "powerfactor") or unit == "pf" ->
        {:power_factor, val}

      String.contains?(name, "apparent") or unit in ["va", "kva"] ->
        va = if unit == "kva" or String.contains?(name, "kva"), do: val * 1000.0, else: val
        {:apparent_va, va}

      String.contains?(name, "percentload") or String.contains?(name, "loadpct") or
          (String.contains?(name, "load") and unit == "pct") ->
        {:load_pct, val}

      String.contains?(name, "frequency") or unit == "hz" ->
        {:frequency_hz, val}

      energy_metric?(name, unit) ->
        kwh =
          if unit == "wh" and not String.contains?(name, "kwh"), do: val / 1000.0, else: val

        {:energy_kwh, kwh}

      active_power_metric?(name, unit) ->
        {:active_power_kw, to_kw(val, name, unit)}

      true ->
        nil
    end
  end

  defp apply_phase_metric_aggregate(acc, :voltage_v, vals) do
    Map.put(acc, :voltage_v, Float.round(Enum.sum(vals) / length(vals), 2))
  end

  defp apply_phase_metric_aggregate(acc, :current_a, vals) do
    Map.put(acc, :current_a, Float.round(Enum.sum(vals), 3))
  end

  defp apply_phase_metric_aggregate(acc, :power_factor, vals) do
    Map.put(acc, :power_factor, Float.round(Enum.sum(vals) / length(vals), 3))
  end

  defp apply_phase_metric_aggregate(acc, :apparent_va, vals) do
    va = Enum.sum(vals)

    acc
    |> Map.put(:apparent_va, Float.round(va, 2))
    |> Map.put(:apparent_kva, Float.round(va / 1000.0, 3))
  end

  defp apply_phase_metric_aggregate(acc, :load_pct, vals) do
    Map.put(acc, :load_pct, Float.round(Enum.sum(vals) / length(vals), 2))
  end

  defp apply_phase_metric_aggregate(acc, :frequency_hz, vals) do
    Map.put(acc, :frequency_hz, Float.round(Enum.sum(vals) / length(vals), 2))
  end

  defp apply_phase_metric_aggregate(acc, :energy_kwh, vals) do
    Map.put(acc, :energy_kwh, Float.round(Enum.sum(vals), 3))
  end

  defp apply_phase_metric_aggregate(acc, :active_power_kw, vals) do
    kw = Enum.sum(vals)

    acc
    |> Map.put(:power_w, Float.round(kw * 1000.0, 2))
    |> Map.put(:power_kw, Float.round(kw, 3))
  end

  defp summarize_subsystem(readings, subsystem) do
    readings
    |> Enum.filter(fn r ->
      sub = get_in(r, [:metadata, "power_subsystem"])
      name = String.downcase(to_string(Map.get(r, :metric_name, "")))
      sub == subsystem or (is_nil(sub) and String.contains?(name, subsystem))
    end)
    |> Enum.reduce(%{}, fn item, acc ->
      val =
        normalize_power_value(
          Map.get(item, :value, 0),
          Map.get(item, :scale),
          Map.get(item, :metadata, %{})
        )

      Map.put_new(acc, Map.get(item, :metric_name), val)
    end)
  end

  defp normalize_power_value(val, scale, meta) do
    is_counter? = String.downcase(to_string(Map.get(meta || %{}, "data_type", ""))) == "counter"
    if is_counter?, do: to_float(val) * parse_scale(scale), else: to_float(val)
  end

  defp parse_scale(nil), do: 1.0
  defp parse_scale(scale), do: to_float(scale)

  defp energy_metric?(name, unit) do
    unit in ["kwh", "wh"] or String.contains?(name, "kwh") or String.contains?(name, "energy")
  end

  defp active_power_metric?(name, unit) do
    not energy_metric?(name, unit) and
      not String.contains?(name, "powerfactor") and
      not String.contains?(name, "apparent") and
      (unit in ["w", "kw"] or String.contains?(name, "power") or String.contains?(name, "watts") or
         String.contains?(name, "kw"))
  end

  defp to_kw(val, name, unit) do
    if unit == "kw" or (String.contains?(name, "kw") and not String.contains?(name, "kwh")) do
      val
    else
      val / 1000.0
    end
  end

  defp existing_period(account_id, period_start, period_end, opts) do
    PowerBillingPeriod
    |> Ash.Query.filter(
      power_billing_account_id == ^account_id and period_start == ^period_start and
        period_end == ^period_end
    )
    |> Ash.read_one(ash_opts(opts))
  end

  defp merge_meta(meta, tags) do
    Map.merge(decode_meta(tags), decode_meta(meta))
  end

  defp decode_meta(map) when is_map(map), do: map

  defp decode_meta(bin) when is_binary(bin) do
    case Jason.decode(bin) do
      {:ok, map} when is_map(map) -> map
      _ -> %{}
    end
  end

  defp decode_meta(_), do: %{}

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

  defp to_unix(%DateTime{} = dt), do: DateTime.to_unix(dt, :second)
  defp to_unix(unix) when is_integer(unix), do: unix
  defp to_unix(_), do: 0

  defp to_float(%Decimal{} = d), do: Decimal.to_float(d)
  defp to_float(n) when is_integer(n), do: n * 1.0
  defp to_float(n) when is_float(n), do: n

  defp to_float(bin) when is_binary(bin) do
    case Float.parse(bin) do
      {v, _} -> v
      :error -> 0.0
    end
  end

  defp to_float(_), do: 0.0

  defp to_decimal(%Decimal{} = d), do: d
  defp to_decimal(n) when is_integer(n), do: Decimal.new(n)
  defp to_decimal(n) when is_float(n), do: Decimal.from_float(n)
  defp to_decimal(_), do: Decimal.new("0")

  defp iso_utc(%DateTime{} = dt), do: Calendar.strftime(dt, "%Y-%m-%d %H:%M:%S")
  defp escape_sql(str), do: String.replace(to_string(str), "'", "''")
end
