defmodule ServiceRadar.Accounting.PowerService do
  @moduledoc """
  Shared API-first domain service for datacenter power topology chains
  (`utility_meter -> ups -> ats -> busway -> rpp -> pdu -> rack_outlet -> device`),
  3-phase UPS/PDU device power telemetry overviews, phase imbalance, and
  kWh energy / peak kW demand billing accounts & periods.
  """

  alias ServiceRadar.Accounting.PercentileCalculator
  alias ServiceRadar.Accounting.PowerBillingAccount
  alias ServiceRadar.Accounting.PowerBillingPeriod
  alias ServiceRadar.Accounting.PowerTopologyEdge
  alias ServiceRadar.Accounting.StatementPdf
  alias ServiceRadar.Accounting.StatementStore
  alias ServiceRadar.Analytics.StarRocks.Env, as: StarRocksEnv
  alias ServiceRadar.Analytics.StarRocks.Query, as: StarRocksQuery
  alias ServiceRadar.Analytics.StarRocks.Readers
  alias ServiceRadar.Repo

  @bucket_seconds PercentileCalculator.bucket_seconds()

  @doc "Lists all power topology edges."
  @spec list_topology_edges(keyword()) :: {:ok, [PowerTopologyEdge.t()]} | {:error, term()}
  def list_topology_edges(opts \\ []) do
    PowerTopologyEdge
    |> Ash.Query.sort(source_kind: :asc, source_uid: :asc, target_uid: :asc)
    |> Ash.read(ash_opts(opts))
  end

  @doc "Creates a power topology edge."
  @spec create_topology_edge(map(), keyword()) ::
          {:ok, PowerTopologyEdge.t()} | {:error, term()}
  def create_topology_edge(attrs, opts \\ []) do
    PowerTopologyEdge
    |> Ash.Changeset.for_create(:create, attrs)
    |> Ash.create(ash_opts(opts))
  end

  @doc "Deletes a power topology edge by ID."
  @spec delete_topology_edge(String.t(), keyword()) :: :ok | {:error, term()}
  def delete_topology_edge(id, opts \\ []) do
    PowerTopologyEdge
    |> Ash.Query.for_read(:by_id, %{id: id})
    |> Ash.read_one(ash_opts(opts))
    |> case do
      {:ok, nil} -> {:error, :not_found}
      {:ok, edge} -> Ash.destroy(edge, ash_opts(opts))
      {:error, reason} -> {:error, reason}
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

  @doc "Lists power billing periods for an account."
  @spec list_periods(String.t(), keyword()) :: {:ok, [PowerBillingPeriod.t()]} | {:error, term()}
  def list_periods(account_id, opts \\ []) do
    limit = opts |> Keyword.get(:limit, 12) |> min(120) |> max(1)

    PowerBillingPeriod
    |> Ash.Query.for_read(:by_account, %{power_billing_account_id: account_id})
    |> Ash.Query.limit(limit)
    |> Ash.read(ash_opts(opts))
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
    readings = Keyword.get(opts, :readings) || fetch_latest_power_readings(device_uid)

    input_phases = group_phase_metrics(readings, "input")
    output_phases = group_phase_metrics(readings, "output")
    bypass_phases = group_phase_metrics(readings, "bypass")
    battery = summarize_subsystem(readings, "battery")
    dc_bus = summarize_subsystem(readings, "dc_bus")
    rectifier = summarize_subsystem(readings, "rectifier")
    inverter = summarize_subsystem(readings, "inverter")

    phase_currents =
      output_phases
      |> Enum.map(&Map.get(&1, :current_a))
      |> Enum.filter(&is_number/1)

    imbalance = PercentileCalculator.phase_imbalance_pct(phase_currents)

    {:ok,
     %{
       device_uid: device_uid,
       backend: Atom.to_string(active_backend()),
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

  @doc """
  Aggregates kWh energy, peak kW demand, and phase imbalance from 5-minute
  power samples.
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
        kw =
          rows
          |> Enum.map(&to_float(Map.get(&1, :kw, 0)))
          |> Enum.sum()

        %{
          bucket_start: ts,
          timestamp: ts |> DateTime.from_unix!() |> DateTime.to_iso8601(),
          kw: Float.round(kw, 3)
        }
      end)

    kw_values = Enum.map(buckets, & &1.kw)
    peak_kw = if kw_values == [], do: 0.0, else: Enum.max(kw_values)
    avg_kw = if kw_values == [], do: 0.0, else: Enum.sum(kw_values) / length(kw_values)
    # kWh per 5-minute bucket = kW * (300 / 3600) = kW / 12
    total_kwh =
      Enum.reduce(kw_values, 0.0, fn kw, acc -> acc + kw * (@bucket_seconds / 3600.0) end)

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
      series: buckets
    }
  end

  @doc """
  Finalizes a power billing period into an immutable `platform.power_billing_periods`
  snapshot and persists its deterministic vector-chart PDF statement.
  """
  @spec finalize_period(PowerBillingAccount.t(), DateTime.t(), DateTime.t(), keyword()) ::
          {:ok, PowerBillingPeriod.t()} | {:error, term()}
  def finalize_period(
        %PowerBillingAccount{} = account,
        %DateTime{} = period_start,
        %DateTime{} = period_end,
        opts \\ []
      ) do
    samples = Keyword.get(opts, :samples, [])
    expected = max(1, div(DateTime.diff(period_end, period_start, :second), @bucket_seconds))

    calc =
      compute_power_period(samples, account.commitment_kw,
        kwh_rate: account.kwh_rate,
        demand_kw_rate: account.demand_kw_rate,
        expected_bucket_count: Keyword.get(opts, :expected_bucket_count, expected),
        phase_currents: Keyword.get(opts, :phase_currents, [])
      )

    period_label = "#{DateTime.to_date(period_start)} to #{DateTime.to_date(period_end)}"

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
        history: [
          %{label: Date.to_iso8601(DateTime.to_date(period_start)), total_kwh: calc.total_kwh}
        ]
      })

    artifact_ref =
      "accounting/power/#{account.id}/#{DateTime.to_unix(period_start)}-#{DateTime.to_unix(period_end)}.pdf"

    with {:ok, _stored} <-
           StatementStore.put(artifact_ref, pdf_bytes,
             put_fn: Keyword.get(opts, :put_fn),
             metadata: %{"power_billing_account_id" => account.id, "period_label" => period_label}
           ) do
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
          metadata: %{"backend" => Atom.to_string(active_backend())}
        })

      PowerBillingPeriod
      |> Ash.Changeset.for_create(:create, attrs)
      |> Ash.create(ash_opts(opts))
    end
  end

  defp fetch_latest_power_readings(device_uid) do
    sql =
      case active_backend() do
        :starrocks ->
          """
          SELECT metric_name, value, unit, tags, `timestamp`
          FROM #{StarRocksEnv.table("timeseries_metrics")}
          WHERE metric_type = 'snmp'
            AND device_id = '#{escape_sql(device_uid)}'
            AND (metric_name LIKE 'ups%' OR metric_name LIKE 'rPDU%' OR metric_name LIKE 'xups%' OR metric_name LIKE 'lgpPwr%' OR metric_name LIKE 'raritan%')
          ORDER BY `timestamp` DESC
          LIMIT 200
          """

        :cnpg ->
          """
          SELECT metric_name, value, unit, metadata, timestamp
          FROM platform.timeseries_metrics
          WHERE metric_type = 'snmp'
            AND device_id = $1
            AND (metric_name LIKE 'ups%' OR metric_name LIKE 'rPDU%' OR metric_name LIKE 'xups%' OR metric_name LIKE 'lgpPwr%' OR metric_name LIKE 'raritan%')
          ORDER BY timestamp DESC
          LIMIT 200
          """
      end

    res =
      case active_backend() do
        :starrocks -> StarRocksQuery.execute(sql)
        :cnpg -> Repo.query(sql, [device_uid])
      end

    case res do
      {:ok, %{rows: rows}} ->
        Enum.map(rows, fn [name, val, unit, meta, ts] ->
          %{
            metric_name: name,
            value: to_float(val),
            unit: unit,
            metadata: decode_meta(meta),
            timestamp: ts
          }
        end)

      {:error, _} ->
        []
    end
  end

  defp group_phase_metrics(readings, subsystem) do
    readings
    |> Enum.filter(fn r ->
      get_in(r, [:metadata, "power_subsystem"]) == subsystem or
        String.contains?(String.downcase(to_string(Map.get(r, :metric_name, ""))), subsystem)
    end)
    |> Enum.group_by(fn r -> get_in(r, [:metadata, "power_phase"]) || "total" end)
    |> Enum.sort_by(fn {phase, _} -> phase end)
    |> Enum.map(fn {phase, items} ->
      Enum.reduce(items, %{phase: phase}, fn item, acc ->
        name = String.downcase(to_string(Map.get(item, :metric_name, "")))
        val = to_float(Map.get(item, :value, 0))

        cond do
          String.contains?(name, "voltage") ->
            Map.put_new(acc, :voltage_v, val)

          String.contains?(name, "current") ->
            Map.put_new(acc, :current_a, val)

          String.contains?(name, "powerfactor") ->
            Map.put_new(acc, :power_factor, val)

          String.contains?(name, "apparent") ->
            Map.put_new(acc, :apparent_va, val)

          String.contains?(name, "percentload") ->
            Map.put_new(acc, :load_pct, val)

          String.contains?(name, "frequency") ->
            Map.put_new(acc, :frequency_hz, val)

          String.contains?(name, "power") or String.contains?(name, "watts") ->
            Map.put_new(acc, :power_w, val)

          true ->
            acc
        end
      end)
    end)
  end

  defp summarize_subsystem(readings, subsystem) do
    readings
    |> Enum.filter(fn r -> get_in(r, [:metadata, "power_subsystem"]) == subsystem end)
    |> Enum.reduce(%{}, fn item, acc ->
      Map.put_new(acc, Map.get(item, :metric_name), to_float(Map.get(item, :value, 0)))
    end)
  end

  defp decode_meta(map) when is_map(map), do: map

  defp decode_meta(bin) when is_binary(bin) do
    case Jason.decode(bin) do
      {:ok, map} when is_map(map) -> map
      _ -> %{}
    end
  end

  defp decode_meta(_), do: %{}

  defp active_backend do
    case Readers.backend(:metrics) do
      :starrocks -> :starrocks
      _ -> :cnpg
    end
  end

  defp ash_opts(opts) do
    opts
    |> Keyword.take([:actor, :scope])
    |> Enum.reject(fn {_k, v} -> is_nil(v) end)
  end

  defp to_unix(%DateTime{} = dt), do: DateTime.to_unix(dt, :second)
  defp to_unix(unix) when is_integer(unix), do: unix
  defp to_unix(_), do: 0

  defp to_float(%Decimal{} = d), do: Decimal.to_float(d)
  defp to_float(n) when is_integer(n), do: n * 1.0
  defp to_float(n) when is_float(n), do: n
  defp to_float(_), do: 0.0

  defp to_decimal(%Decimal{} = d), do: d
  defp to_decimal(n) when is_integer(n), do: Decimal.new(n)
  defp to_decimal(n) when is_float(n), do: Decimal.from_float(n)
  defp to_decimal(_), do: Decimal.new("0")

  defp escape_sql(str), do: String.replace(to_string(str), "'", "''")
end
