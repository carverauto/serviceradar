defmodule ServiceRadar.Analytics.StarRocks.FlowConsumers do
  @moduledoc """
  StarRocks flow reads for the consumers that query flows without going through
  SRQL: the dashboard throughput sparkline and the device page's "has this
  device any flows?" probes.

  They used to read `platform.ocsf_network_activity` and its CNPG aggregates
  directly, so moving flows to the warehouse moved every NetFlow page and left
  these behind on a copy nothing writes any more. Flows are warehouse-only: a
  caller routes through `ServiceRadar.Analytics.StarRocks.Readers`
  (`Readers.backend(:flows)` or `Readers.fetch/2`), reads the warehouse when
  StarRocks is enabled, and renders empty or unavailable on
  `{:error, :starrocks_required}` -- never a CNPG fallback.

  Values reach the Frontend as literals, because it is queried over the text
  protocol. An address is therefore rendered by `Literal.address/1`, which
  refuses anything but a plain IP address, and a time from a `DateTime`.

  The hourly rollup is an async materialized view, and an unrefreshed one
  returns short counts with no error. A whole-hour bucket therefore reads it
  only when `RollupFreshness` says it has caught up; a stale or missing view,
  or a failed probe, reads the raw warehouse table instead, which yields the
  same sampling-weighted quantity. `RollupFreshnessCache` lets the queries of
  one dashboard render share the probes.
  """

  alias ServiceRadar.Analytics.StarRocks.Env
  alias ServiceRadar.Analytics.StarRocks.Literal
  alias ServiceRadar.Analytics.StarRocks.Query
  alias ServiceRadar.Analytics.StarRocks.RollupFreshness

  @hour 3_600
  @max_in_values 200

  # What the hourly rollup stores, so a sparkline read from the raw table and
  # one read from the rollup are the same quantity: the sampling-weighted total
  # the NetFlow pages chart.
  @weight "GREATEST(COALESCE(sampling_rate, 1), 1)"
  @raw_bytes "SUM(COALESCE(bytes_total, COALESCE(bytes_in, 0) + COALESCE(bytes_out, 0)) * #{@weight})"
  @raw_packets "SUM(COALESCE(packets_total, COALESCE(packets_in, 0) + COALESCE(packets_out, 0)) * #{@weight})"

  @doc """
  The newest `limit` traffic buckets at or after `cutoff`, oldest first, as
  `[bucket, bytes_total, packets_total, flow_count]`.

  A bucket of whole hours reads the hourly rollup while it is fresh; anything
  finer, or a stale rollup, reads the raw table. Only `limit` buckets can be
  returned, so the scan never starts earlier than `limit` buckets before `:now`
  (default `DateTime.utc_now/0`), however old `cutoff` is. The lower edge is
  floored to the bucket, so it selects the same rows from either source.
  """
  @spec traffic_rows(DateTime.t(), pos_integer(), pos_integer(), keyword()) ::
          {:ok, [list()]} | {:error, term()}
  def traffic_rows(%DateTime{} = cutoff, bucket_seconds, limit, opts \\ [])
      when is_integer(bucket_seconds) and bucket_seconds > 0 and is_integer(limit) and limit > 0 do
    {table, time, bytes, packets, flows} = traffic_source(bucket_seconds, opts)
    lower = lower_edge(cutoff, bucket_seconds, limit, opts)

    sql =
      "SELECT bucket, bytes_total, packets_total, flow_count FROM (" <>
        "SELECT time_slice(#{time}, INTERVAL #{bucket_seconds} SECOND) AS bucket, " <>
        "#{bytes} AS bytes_total, #{packets} AS packets_total, #{flows} AS flow_count " <>
        "FROM #{table} WHERE #{time} >= '#{iso(lower)}' " <>
        "GROUP BY 1 ORDER BY 1 DESC LIMIT #{limit}) recent ORDER BY bucket ASC"

    rows(opts, sql)
  end

  defp traffic_source(bucket_seconds, opts) when rem(bucket_seconds, @hour) == 0 do
    if RollupFreshness.fresh?(:flows, opts) do
      {Env.table("ocsf_network_activity_hourly"), "bucket", "SUM(bytes_total)",
       "SUM(packets_total)", "SUM(flow_count)"}
    else
      raw_traffic_source()
    end
  end

  defp traffic_source(_bucket_seconds, _opts), do: raw_traffic_source()

  defp raw_traffic_source,
    do: {Env.table("ocsf_network_activity"), "`time`", @raw_bytes, @raw_packets, "COUNT(*)"}

  defp lower_edge(cutoff, bucket_seconds, limit, opts) do
    now = Keyword.get_lazy(opts, :now, &DateTime.utc_now/0)
    drawable = DateTime.to_unix(now) - limit * bucket_seconds
    edge = max(DateTime.to_unix(cutoff), drawable)

    DateTime.from_unix!(edge - Integer.mod(edge, bucket_seconds))
  end

  @doc """
  Whether any flow at or after `since` has `ip` as its source or destination.

  A value that is not an address cannot equal a stored flow address, so it is
  `{:ok, false}` without a query.
  """
  @spec seen_for_ip?(term(), DateTime.t(), keyword()) :: {:ok, boolean()} | {:error, term()}
  def seen_for_ip?(ip, %DateTime{} = since, opts \\ []) do
    case Literal.address(ip) do
      {:ok, literal} ->
        exists?(opts, since, "(src_endpoint_ip = #{literal} OR dst_endpoint_ip = #{literal})")

      :error ->
        {:ok, false}
    end
  end

  @doc """
  Whether any flow at or after `since` was exported by `sampler`. A value that
  is not an address is `{:ok, false}` without a query.
  """
  @spec seen_for_sampler?(term(), DateTime.t(), keyword()) :: {:ok, boolean()} | {:error, term()}
  def seen_for_sampler?(sampler, %DateTime{} = since, opts \\ []) do
    case Literal.address(sampler) do
      {:ok, literal} -> exists?(opts, since, "sampler_address = #{literal}")
      :error -> {:ok, false}
    end
  end

  @doc """
  Whether any flow at or after `since` matches any address in `ips` (as source
  or destination) or any address in `samplers` (as exporter).

  Values that are not plain IP addresses are dropped before querying, and
  duplicate addresses are removed. When nothing valid remains, `{:ok, false}`
  is returned without querying the warehouse.
  """
  @spec seen_for_any?([term()], [term()], DateTime.t(), keyword()) ::
          {:ok, boolean()} | {:error, term()}
  def seen_for_any?(ips, samplers, %DateTime{} = since, opts \\ [])
      when is_list(ips) and is_list(samplers) do
    ip_literals = address_literals(ips)
    sampler_literals = address_literals(samplers)

    ip_literals
    |> any_predicate_batches(sampler_literals)
    |> any_exists?(opts, since)
  end

  defp address_literals(values) do
    values
    |> Enum.flat_map(fn value ->
      case Literal.address(value) do
        {:ok, literal} -> [literal]
        :error -> []
      end
    end)
    |> Enum.uniq()
  end

  defp any_predicate_batches(ip_literals, sampler_literals) do
    ip_chunks = Enum.chunk_every(ip_literals, @max_in_values)
    sampler_chunks = Enum.chunk_every(sampler_literals, @max_in_values)

    case {ip_chunks, sampler_chunks} do
      {[], []} ->
        []

      {[ips], [samplers]} ->
        ["(#{ip_in_predicate(ips)} OR #{sampler_in_predicate(samplers)})"]

      {ip_groups, sampler_groups} ->
        Enum.map(ip_groups, &"(#{ip_in_predicate(&1)})") ++
          Enum.map(sampler_groups, &sampler_in_predicate/1)
    end
  end

  defp ip_in_predicate(literals) do
    in_list = Enum.join(literals, ", ")
    "src_endpoint_ip IN (#{in_list}) OR dst_endpoint_ip IN (#{in_list})"
  end

  defp sampler_in_predicate(literals) do
    "sampler_address IN (#{Enum.join(literals, ", ")})"
  end

  defp any_exists?([], _opts, _since), do: {:ok, false}

  defp any_exists?([predicate | rest], opts, since) do
    case exists?(opts, since, predicate) do
      {:ok, true} -> {:ok, true}
      {:ok, false} -> any_exists?(rest, opts, since)
      {:error, reason} -> {:error, reason}
    end
  end

  defp exists?(opts, since, predicate) do
    sql =
      "SELECT 1 FROM #{Env.table("ocsf_network_activity")} " <>
        "WHERE `time` >= '#{iso(since)}' AND #{predicate} LIMIT 1"

    case rows(opts, sql) do
      {:ok, rows} -> {:ok, rows != []}
      {:error, reason} -> {:error, reason}
    end
  end

  defp rows(opts, sql) do
    case Keyword.get(opts, :query, &Query.execute/1).(sql) do
      {:ok, %{rows: rows}} -> {:ok, rows}
      {:error, reason} -> {:error, reason}
    end
  end

  defp iso(%DateTime{} = dt), do: dt |> DateTime.shift_zone!("Etc/UTC") |> DateTime.to_iso8601()
end
