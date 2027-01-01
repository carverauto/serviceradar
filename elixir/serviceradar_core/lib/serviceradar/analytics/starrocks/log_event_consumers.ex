defmodule ServiceRadar.Analytics.StarRocks.LogEventConsumers do
  @moduledoc """
  StarRocks history reads for the log and event consumers that do not go through
  SRQL.

  Current alert state, anomaly episodes and addon heartbeats stay on CNPG. These
  helpers run only when `Readers.mode_for/1` is `starrocks` for `:logs` or
  `:events`.
  """

  alias ServiceRadar.Analytics.StarRocks.Env
  alias ServiceRadar.Analytics.StarRocks.Literal
  alias ServiceRadar.Analytics.StarRocks.Query
  alias ServiceRadar.Analytics.StarRocks.Readers
  alias ServiceRadar.Analytics.StarRocks.RollupFreshness

  @max_in_values 200

  @spec fetch(atom(), keyword()) :: term()
  def fetch(dataset, opts) when dataset in [:logs, :events] and is_list(opts) do
    Readers.fetch(dataset, %{
      cnpg: Keyword.fetch!(opts, :cnpg),
      starrocks: Keyword.fetch!(opts, :starrocks)
    })
  end

  @spec event_window_rows(DateTime.t(), DateTime.t(), pos_integer(), keyword()) ::
          {:ok, %{rows: [list()]}} | {:error, term()}
  def event_window_rows(start_at, end_at, bucket_seconds, opts \\ [])
      when is_struct(start_at, DateTime) and is_struct(end_at, DateTime) and
             is_integer(bucket_seconds) and
             bucket_seconds > 0 do
    {table, column, total} = event_window_source(bucket_seconds, opts)
    {lower, upper} = window_bounds(start_at, end_at, bucket_seconds)

    sql =
      """
      SELECT time_slice(`#{column}`, INTERVAL #{bucket_seconds} SECOND), \
      COALESCE(severity_id, 0), #{total} \
      FROM #{table} \
      WHERE `#{column}` >= '#{iso(lower)}' AND `#{column}` < '#{iso(upper)}'\
      #{partition_predicate(column, lower, upper)} \
      GROUP BY 1, 2 ORDER BY 1, 2
      """

    case query(opts).(sql) do
      {:ok, %{rows: rows}} -> {:ok, %{rows: Enum.flat_map(rows, &normalize_window_row/1)}}
      {:error, reason} -> {:error, reason}
    end
  end

  # events_hourly (priv/starrocks/0017) already groups by hour and severity, so
  # a whole-hour bucket re-aggregates from it with SUM(total_count). A sub-hour
  # bucket cannot, and stays on the raw table. A stale view also falls back to
  # the raw StarRocks table: an unrefreshed async MV returns short counts.
  defp event_window_source(bucket_seconds, opts) when rem(bucket_seconds, 3600) == 0 do
    if RollupFreshness.fresh?(:events, opts) do
      {Env.table("events_hourly"), "bucket", "SUM(total_count)"}
    else
      {Env.table("events"), "time", "COUNT(*)"}
    end
  end

  defp event_window_source(_bucket_seconds, _opts) do
    {Env.table("events"), "time", "COUNT(*)"}
  end

  # events_hourly is partitioned by `day`, not `bucket`, so a window on `bucket`
  # alone scans every partition the view holds. Every bucket in
  # `[lower, upper)` lies on a day in `[floor_day(lower), upper)`, which prunes
  # to the window's own days without changing the rows it selects. The raw
  # table is partitioned on `time` itself and needs nothing more.
  defp partition_predicate("bucket", lower, upper),
    do: " AND `day` >= '#{iso(floor_day(lower))}' AND `day` < '#{iso(upper)}'"

  defp partition_predicate(_column, _lower, _upper), do: ""

  # A whole-hour bucket is scored on the hour, and window bounds are
  # `now - seconds`..`now` and never hour-aligned, so both edge hours belong in
  # the answer whole. The bounds follow the bucket, never the source: the
  # freshness gate swaps `events_hourly` for `events` underneath the same
  # window, and a bound that moved with it would change an edge point's value
  # with no error -- `bucket < end` admits the row covering the whole hour
  # holding `end`, while `time < end` truncates it.
  defp window_bounds(start_at, end_at, bucket_seconds) when rem(bucket_seconds, 3600) == 0,
    do: {floor_hour(start_at), DateTime.shift(floor_hour(end_at), hour: 1)}

  defp window_bounds(start_at, end_at, _bucket_seconds), do: {start_at, end_at}

  defp floor_hour(%DateTime{} = at), do: %{at | minute: 0, second: 0, microsecond: {0, 0}}

  defp floor_day(%DateTime{} = at), do: %{floor_hour(at) | hour: 0}

  @spec dns_rpz_clients(pos_integer(), pos_integer(), keyword()) ::
          {:ok, %{rows: [list()]}} | {:error, term()}
  def dns_rpz_clients(lookback_hours, max_hosts, opts \\ [])
      when is_integer(lookback_hours) and lookback_hours > 0 and is_integer(max_hosts) and
             max_hosts > 0 do
    sql =
      """
      SELECT src_endpoint_ip, firewall_rule_name, MAX(`time`) \
      FROM #{Env.table("events")} \
      WHERE class_uid = 4003 \
        AND `time` > DATE_ADD(NOW(), INTERVAL -#{lookback_hours} HOUR) \
        AND firewall_rule_name IS NOT NULL AND firewall_rule_name != '' \
        AND src_endpoint_ip IS NOT NULL AND src_endpoint_ip != '' \
      GROUP BY src_endpoint_ip, firewall_rule_name \
      ORDER BY MAX(`time`) DESC, src_endpoint_ip, firewall_rule_name \
      LIMIT #{max_hosts}
      """

    case query(opts).(sql) do
      {:ok, %{rows: rows}} -> {:ok, %{rows: rows}}
      {:error, reason} -> {:error, reason}
    end
  end

  @spec anomaly_detection_present?(DateTime.t(), keyword()) :: {:ok, boolean()} | {:error, term()}
  def anomaly_detection_present?(since, opts \\ []) when is_struct(since, DateTime) do
    sql =
      "SELECT 1 FROM #{Env.table("events")} WHERE `time` >= '#{iso(since)}' " <>
        "AND class_uid = 2004 AND source_type = 'anomaly_detection' LIMIT 1"

    case query(opts).(sql) do
      {:ok, %{num_rows: n}} when is_integer(n) -> {:ok, n > 0}
      {:ok, %{rows: rows}} when is_list(rows) -> {:ok, rows != []}
      {:error, reason} -> {:error, reason}
    end
  end

  @spec logs_window_bounds(keyword()) ::
          {:ok, %{latest: DateTime.t() | nil, earliest: DateTime.t() | nil}} | {:error, term()}
  def logs_window_bounds(opts \\ []) do
    sql =
      "SELECT MAX(`timestamp`), MIN(`timestamp`) FROM #{Env.table("logs")} " <>
        "WHERE `timestamp` >= DATE_ADD(NOW(), INTERVAL -24 HOUR)"

    case query(opts).(sql) do
      {:ok, %{rows: []}} ->
        {:ok, %{latest: nil, earliest: nil}}

      {:ok, %{rows: [[latest, earliest] | _]}} ->
        {:ok, %{latest: to_datetime(latest), earliest: to_datetime(earliest)}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  Whether any SNMP trap log at or after `since` matches any address in
  `source_ips` (`source_ip`) or any hostname in `hostnames` (`service_name` or
  `resource_attributes['host.name']`).

  Invalid addresses and blank hostnames are dropped, duplicates are removed, and
  empty inputs return `{:ok, false}` without querying the warehouse.
  """
  @spec snmp_traps_present?([term()], [term()], DateTime.t(), keyword()) ::
          {:ok, boolean()} | {:error, term()}
  def snmp_traps_present?(source_ips, hostnames, since, opts \\ [])
      when is_list(source_ips) and is_list(hostnames) and is_struct(since, DateTime) do
    ip_literals =
      source_ips
      |> Enum.flat_map(fn value ->
        case Literal.address(value) do
          {:ok, literal} -> [literal]
          :error -> []
        end
      end)
      |> Enum.uniq()

    hostname_literals =
      hostnames
      |> Enum.filter(&is_binary/1)
      |> Enum.map(&String.trim/1)
      |> Enum.reject(&(&1 == ""))
      |> Enum.uniq()
      |> Enum.map(&Literal.string/1)

    ip_literals
    |> snmp_trap_predicate_batches(hostname_literals)
    |> any_snmp_trap_present?(since, opts)
  end

  defp snmp_trap_predicate_batches(ip_literals, hostname_literals) do
    ip_chunks = Enum.chunk_every(ip_literals, @max_in_values)
    hostname_chunks = Enum.chunk_every(hostname_literals, @max_in_values)

    case {ip_chunks, hostname_chunks} do
      {[], []} ->
        []

      {[ips], [hosts]} ->
        ["(#{snmp_ip_predicate(ips)} OR #{snmp_hostname_predicate(hosts)})"]

      {ip_groups, host_groups} ->
        Enum.map(ip_groups, &snmp_ip_predicate/1) ++
          Enum.map(host_groups, &"(#{snmp_hostname_predicate(&1)})")
    end
  end

  defp snmp_ip_predicate(literals), do: "source_ip IN (#{Enum.join(literals, ", ")})"

  defp snmp_hostname_predicate(literals) do
    in_list = Enum.join(literals, ", ")

    ~s|service_name IN (#{in_list}) OR get_json_string(resource_attributes, '$."host.name"') IN (#{in_list})|
  end

  defp any_snmp_trap_present?([], _since, _opts), do: {:ok, false}

  defp any_snmp_trap_present?([predicate | rest], since, opts) do
    sql =
      "SELECT 1 FROM #{Env.table("logs")} " <>
        "WHERE `timestamp` >= '#{iso_utc(since)}' AND source = 'snmp' " <>
        "AND #{predicate} LIMIT 1"

    case query(opts).(sql) do
      {:ok, %{num_rows: n}} when is_integer(n) and n > 0 -> {:ok, true}
      {:ok, %{num_rows: 0}} -> any_snmp_trap_present?(rest, since, opts)
      {:ok, %{rows: [_ | _]}} -> {:ok, true}
      {:ok, %{rows: []}} -> any_snmp_trap_present?(rest, since, opts)
      {:error, reason} -> {:error, reason}
    end
  end

  defp query(opts), do: Keyword.get(opts, :query, &Query.execute/1)

  defp iso(%DateTime{} = dt), do: DateTime.to_iso8601(dt)

  defp iso_utc(%DateTime{} = dt),
    do: dt |> DateTime.shift_zone!("Etc/UTC") |> DateTime.to_iso8601()

  defp normalize_window_row([bucket, severity, count]) do
    case to_datetime(bucket) do
      nil -> []
      datetime -> [[datetime, to_int(severity), to_int(count)]]
    end
  end

  defp normalize_window_row(_), do: []

  defp to_datetime(%DateTime{} = value), do: value

  defp to_datetime(%NaiveDateTime{} = value), do: DateTime.from_naive!(value, "Etc/UTC")

  defp to_datetime(value) when is_integer(value) do
    DateTime.from_unix!(value)
  end

  defp to_datetime(value) when is_binary(value) do
    cond do
      match?({:ok, _, _}, DateTime.from_iso8601(value)) ->
        {:ok, datetime, _} = DateTime.from_iso8601(value)
        datetime

      match?({:ok, _}, NaiveDateTime.from_iso8601(value)) ->
        {:ok, naive} = NaiveDateTime.from_iso8601(value)
        DateTime.from_naive!(naive, "Etc/UTC")

      true ->
        nil
    end
  end

  defp to_datetime(_), do: nil

  defp to_int(value) when is_integer(value), do: value

  defp to_int(value) when is_float(value), do: trunc(value)

  defp to_int(value) when is_binary(value) do
    case Integer.parse(value) do
      {int, _} -> int
      :error -> 0
    end
  end

  defp to_int(_), do: 0
end
