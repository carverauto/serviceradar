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
  alias ServiceRadar.Accounting.StatementPdf
  alias ServiceRadar.Accounting.StatementStore
  alias ServiceRadar.Analytics.StarRocks.Env, as: StarRocksEnv
  alias ServiceRadar.Analytics.StarRocks.Query, as: StarRocksQuery
  alias ServiceRadar.Analytics.StarRocks.Readers
  alias ServiceRadar.Repo

  require Ash.Query

  @bucket_seconds PercentileCalculator.bucket_seconds()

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

  @doc "Lists up to 12 most recent periods for a billing account."
  @spec list_periods(String.t(), keyword()) :: {:ok, [BillingPeriod.t()]} | {:error, term()}
  def list_periods(billing_account_id, opts \\ []) do
    limit = opts |> Keyword.get(:limit, 12) |> min(120) |> max(1)

    BillingPeriod
    |> Ash.Query.for_read(:by_account, %{billing_account_id: billing_account_id})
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
  Computes exact 95th-percentile billing stats, renders and persists the
  immutable vector-chart PDF statement artifact, and inserts an immutable closed
  `platform.billing_periods` row.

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
    with :ok <- validate_window(period_start, period_end) do
      case existing_period(account.id, period_start, period_end, opts) do
        {:ok, %BillingPeriod{status: "closed"} = existing} ->
          {:ok, existing}

        {:ok, nil} ->
          do_finalize_period(account, period_start, period_end, opts)

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  @doc """
  Lists 12-period comparison payload combining finalized snapshots.
  """
  @spec twelve_period_comparison(String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def twelve_period_comparison(billing_account_id, opts \\ []) do
    with {:ok, periods} <- list_periods(billing_account_id, Keyword.put(opts, :limit, 12)) do
      ordered = Enum.reverse(periods)

      {:ok,
       %{
         billing_account_id: billing_account_id,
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
  Computes aggregated backbone capacity series and `Now/Avg/Max/95th/Total`
  summary table for a backbone group.
  """
  @spec backbone_group_series(String.t(), DateTime.t(), DateTime.t(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def backbone_group_series(group_id, %DateTime{} = start_dt, %DateTime{} = end_dt, opts \\ []) do
    with {:ok, group} <- get_backbone_group(group_id, opts) do
      ports = Map.get(group.members || %{}, "ports", [])
      member_keys = Enum.map(ports, &port_key_from_map/1)

      samples =
        Keyword.get(opts, :samples) || fetch_traffic_samples(ports, start_dt, end_dt, opts)

      agg = PercentileCalculator.aggregate_backbone(samples, member_ports: member_keys)

      {:ok,
       Map.merge(agg, %{
         group_id: group.id,
         group_name: group.name,
         window_start: DateTime.to_iso8601(start_dt),
         window_end: DateTime.to_iso8601(end_dt)
       })}
    end
  end

  @doc """
  Returns dual-axis interface traffic (bps) paired with packet errors and
  discards (err/s) for a single interface UID.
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
    points =
      Keyword.get(opts, :points) || fetch_dual_axis_points(interface_uid, start_dt, end_dt, opts)

    {:ok,
     %{
       interface_uid: interface_uid,
       window_start: DateTime.to_iso8601(start_dt),
       window_end: DateTime.to_iso8601(end_dt),
       points: points
     }}
  end

  defp do_finalize_period(account, period_start, period_end, opts) do
    members =
      case account.port_members do
        list when is_list(list) -> Enum.filter(list, & &1.active)
        _ -> []
      end

    member_keys = Enum.map(members, &"#{&1.device_uid}:#{&1.interface_uid}")

    samples =
      Keyword.get(opts, :samples) ||
        fetch_traffic_samples(
          Enum.map(
            members,
            &%{device_uid: &1.device_uid, interface_uid: &1.interface_uid, if_index: &1.if_index}
          ),
          period_start,
          period_end,
          opts
        )

    expected_buckets = expected_bucket_count(period_start, period_end, opts)

    with {:ok, calc} <-
           PercentileCalculator.compute(samples,
             calculation_method: account.calculation_method,
             commitment_bps: account.commitment_bps,
             member_ports: member_keys,
             expected_bucket_count: expected_buckets
           ),
         {:ok, history} <- list_periods(account.id, Keyword.put(opts, :limit, 11)) do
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
        "accounting/traffic/#{account.id}/#{DateTime.to_unix(period_start)}-#{DateTime.to_unix(period_end)}.pdf"

      with {:ok, _stored} <-
             StatementStore.put(artifact_ref, pdf_bytes,
               put_fn: Keyword.get(opts, :put_fn),
               metadata: %{"billing_account_id" => account.id, "period_label" => period_label}
             ) do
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
          metadata: %{"backend" => Atom.to_string(active_backend())}
        }

        BillingPeriod
        |> Ash.Changeset.for_create(:create, attrs)
        |> Ash.create(ash_opts(opts))
      end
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

  defp validate_window(start_dt, end_dt) do
    if DateTime.after?(end_dt, start_dt) do
      :ok
    else
      {:error, :invalid_period_window}
    end
  end

  defp expected_bucket_count(start_dt, end_dt, opts) do
    case Keyword.get(opts, :expected_bucket_count) do
      n when is_integer(n) and n > 0 ->
        n

      _ ->
        diff = DateTime.diff(end_dt, start_dt, :second)
        max(1, div(diff, @bucket_seconds))
    end
  end

  defp fetch_traffic_samples([], _start_dt, _end_dt, _opts), do: []

  defp fetch_traffic_samples(ports, start_dt, end_dt, opts) do
    case active_backend() do
      :starrocks -> fetch_starrocks_traffic_samples(ports, start_dt, end_dt, opts)
      :cnpg -> fetch_cnpg_traffic_samples(ports, start_dt, end_dt)
    end
  end

  defp fetch_cnpg_traffic_samples(ports, start_dt, end_dt) do
    device_ids =
      ports
      |> Enum.map(&Map.get(&1, :device_uid, Map.get(&1, "device_uid")))
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()

    if device_ids == [] do
      []
    else
      sql = """
      SELECT timestamp, device_id, COALESCE(if_index, 0) AS if_index, metric_name, value
      FROM platform.timeseries_metrics
      WHERE metric_type = 'snmp'
        AND metric_name IN ('ifHCInOctets', 'ifHCOutOctets', 'ifInOctets', 'ifOutOctets')
        AND device_id = ANY($1)
        AND timestamp >= $2
        AND timestamp < $3
      ORDER BY timestamp ASC
      """

      case Repo.query(sql, [device_ids, start_dt, end_dt]) do
        {:ok, %{rows: rows}} -> rows_to_samples(rows, ports)
        {:error, _} -> []
      end
    end
  end

  defp fetch_starrocks_traffic_samples(ports, start_dt, end_dt, _opts) do
    device_ids =
      ports
      |> Enum.map(&Map.get(&1, :device_uid, Map.get(&1, "device_uid")))
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()

    if device_ids == [] do
      []
    else
      quoted = Enum.map_join(device_ids, ", ", &"'#{escape_sql(&1)}'")
      table = StarRocksEnv.table("timeseries_metrics")

      sql = """
      SELECT `timestamp`, device_id, COALESCE(if_index, 0) AS if_index, metric_name, value
      FROM #{table}
      WHERE metric_type = 'snmp'
        AND metric_name IN ('ifHCInOctets', 'ifHCOutOctets', 'ifInOctets', 'ifOutOctets')
        AND device_id IN (#{quoted})
        AND `timestamp` >= '#{iso_utc(start_dt)}'
        AND `timestamp` < '#{iso_utc(end_dt)}'
      ORDER BY `timestamp` ASC
      """

      case StarRocksQuery.execute(sql) do
        {:ok, %{rows: rows}} -> rows_to_samples(rows, ports)
        {:error, _} -> []
      end
    end
  end

  defp fetch_dual_axis_points(interface_uid, start_dt, end_dt, _opts) do
    sql =
      case active_backend() do
        :starrocks ->
          """
          SELECT
            FROM_UNIXTIME(FLOOR(UNIX_TIMESTAMP(`timestamp`) / 300) * 300) AS bucket_ts,
            metric_name,
            AVG(value) AS avg_val
          FROM #{StarRocksEnv.table("timeseries_metrics")}
          WHERE metric_type = 'snmp'
            AND metric_name IN ('ifHCInOctets','ifHCOutOctets','ifInErrors','ifOutErrors','ifInDiscards','ifOutDiscards')
            AND tags LIKE '%#{escape_sql(interface_uid)}%'
            AND `timestamp` >= '#{iso_utc(start_dt)}'
            AND `timestamp` < '#{iso_utc(end_dt)}'
          GROUP BY 1, 2
          ORDER BY 1 ASC
          """

        :cnpg ->
          """
          SELECT
            to_timestamp(floor(extract(epoch FROM timestamp) / 300) * 300) AS bucket_ts,
            metric_name,
            AVG(value) AS avg_val
          FROM platform.timeseries_metrics
          WHERE metric_type = 'snmp'
            AND metric_name IN ('ifHCInOctets','ifHCOutOctets','ifInErrors','ifOutErrors','ifInDiscards','ifOutDiscards')
            AND tags->>'interface_uid' = $1
            AND timestamp >= $2
            AND timestamp < $3
          GROUP BY 1, 2
          ORDER BY 1 ASC
          """
      end

    result =
      case active_backend() do
        :starrocks -> StarRocksQuery.execute(sql)
        :cnpg -> Repo.query(sql, [interface_uid, start_dt, end_dt])
      end

    case result do
      {:ok, %{rows: rows}} ->
        rows
        |> Enum.group_by(fn [ts, _name, _val] -> to_iso(ts) end)
        |> Enum.sort_by(fn {ts, _} -> ts end)
        |> Enum.map(fn {ts, entries} ->
          map = Map.new(entries, fn [_t, name, val] -> {name, to_number(val)} end)

          %{
            timestamp: ts,
            in_bps: round(Map.get(map, "ifHCInOctets", 0) * 8 / @bucket_seconds),
            out_bps: round(Map.get(map, "ifHCOutOctets", 0) * 8 / @bucket_seconds),
            in_errors_per_sec: Float.round(Map.get(map, "ifInErrors", 0) / @bucket_seconds, 4),
            out_errors_per_sec: Float.round(Map.get(map, "ifOutErrors", 0) / @bucket_seconds, 4),
            in_discards_per_sec:
              Float.round(Map.get(map, "ifInDiscards", 0) / @bucket_seconds, 4),
            out_discards_per_sec:
              Float.round(Map.get(map, "ifOutDiscards", 0) / @bucket_seconds, 4)
          }
        end)

      {:error, _} ->
        []
    end
  end

  defp rows_to_samples(rows, ports) do
    index_lookup =
      Map.new(ports, fn p ->
        dev = Map.get(p, :device_uid, Map.get(p, "device_uid"))
        idx = Map.get(p, :if_index, Map.get(p, "if_index")) || 0
        key = port_key_from_map(p)
        {{dev, idx}, key}
      end)

    Enum.flat_map(rows, fn [ts, device_id, if_index, metric_name, val] ->
      case Map.get(index_lookup, {device_id, if_index}) do
        nil ->
          []

        port_key ->
          num = to_number(val)

          base = %{timestamp: to_datetime(ts), port_key: port_key}

          case metric_name do
            m when m in ["ifHCInOctets", "ifInOctets"] ->
              [Map.put(base, :in_octets_delta, num)]

            m when m in ["ifHCOutOctets", "ifOutOctets"] ->
              [Map.put(base, :out_octets_delta, num)]

            _ ->
              []
          end
      end
    end)
  end

  defp port_key_from_map(p) do
    dev = Map.get(p, :device_uid, Map.get(p, "device_uid", ""))
    iface = Map.get(p, :interface_uid, Map.get(p, "interface_uid", ""))
    "#{dev}:#{iface}"
  end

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

  defp to_datetime(%DateTime{} = dt), do: dt
  defp to_datetime(%NaiveDateTime{} = ndt), do: DateTime.from_naive!(ndt, "Etc/UTC")

  defp to_datetime(bin) when is_binary(bin) do
    case DateTime.from_iso8601(bin) do
      {:ok, dt, _} -> dt
      _ -> DateTime.utc_now()
    end
  end

  defp to_iso(%DateTime{} = dt), do: DateTime.to_iso8601(dt)

  defp to_iso(%NaiveDateTime{} = ndt),
    do: ndt |> DateTime.from_naive!("Etc/UTC") |> DateTime.to_iso8601()

  defp to_iso(bin) when is_binary(bin), do: bin
  defp to_iso(other), do: to_string(other)

  defp iso_utc(%DateTime{} = dt), do: Calendar.strftime(dt, "%Y-%m-%d %H:%M:%S")
  defp escape_sql(str), do: String.replace(to_string(str), "'", "''")

  defp to_number(n) when is_integer(n), do: n * 1.0
  defp to_number(n) when is_float(n), do: n
  defp to_number(%Decimal{} = d), do: Decimal.to_float(d)
  defp to_number(_), do: 0.0
end
