defmodule ServiceRadarWebNG.Devices.WorkloadMetrics do
  @moduledoc """
  Recent resource use by workload on one authorized device. Labels describe
  observations, never device ownership. Only the newest pair of observations
  from the same producer and workload instance can produce a rate.
  """

  alias ServiceRadarWebNG.Api.Access
  alias ServiceRadarWebNG.SRQL.EntityAccess

  @names ~w(workload.cpu.usage_usec workload.memory.current workload.pids.current workload.io.rbytes workload.io.wbytes)
  @window_limit 4096
  @max_interval_us 300_000_000
  @row_limit 50

  def fetch(scope, uid) do
    with :ok <- EntityAccess.authorize("in:devices", scope),
         :ok <- EntityAccess.authorize("in:timeseries_metrics", scope),
         {:ok, %{uid: authorized_uid}} <- Access.get_device(scope, uid),
         {:ok, %{"results" => rows}} when is_list(rows) <-
           Access.execute_query(scope, %{"query" => query(authorized_uid), "limit" => @window_limit}) do
      {:ok, summarize(rows, authorized_uid)}
    else
      {:error, _} = error -> error
      _ -> {:error, :unavailable}
    end
  end

  def for_display(scope, uid) do
    case fetch(scope, uid) do
      {:ok, rows} -> rows
      {:error, _} -> []
    end
  end

  defp query(uid) do
    names = Enum.map_join(@names, ",", &~s("#{&1}"))

    ~s|in:timeseries_metrics uid:"#{uid}" metric_type:"sysmon.workload" metric_name:(#{names}) time:last_15m sort:timestamp:desc limit:#{@window_limit}|
  end

  @doc "Fold raw, device-scoped SRQL rows into the most recent observations, ordered by CPU."
  def summarize(rows, uid) do
    rows
    |> Enum.reduce(%{}, &add_row(&1, uid, &2))
    |> Enum.map(&summary/1)
    |> Enum.sort_by(&{&1.cpu_cores || -1, &1.memory_bytes || -1, &1.name}, :desc)
    |> Enum.take(@row_limit)
  end

  defp add_row(%{"metric_name" => name, "agent_id" => agent, "timestamp" => stamp} = row, uid, acc)
       when name in @names and is_binary(agent) and agent != "" and is_binary(stamp) do
    with ^uid <- row["uid"] || row["device_id"],
         {:ok, observed} <- timestamp(stamp),
         %{} = tags <- object(row["tags"]),
         %{} = metadata <- object(row["metadata"]),
         anchor when is_binary(anchor) and anchor != "" <- metadata["reset_anchor"],
         key when is_binary(key) and key != "" <- tags["cgroup_path"] || tags["container_id"],
         value when is_integer(value) <- unsigned(metadata["raw_value"]) do
      producer = {row["partition"], agent, key}
      time = DateTime.to_unix(observed, :microsecond)
      point = %{name => value, anchor: anchor, tags: tags, metadata: metadata, time: time}
      Map.update(acc, producer, %{time => point}, &merge_point(&1, point, name))
    else
      _ -> acc
    end
  end

  defp add_row(_, _, acc), do: acc

  # CNPG returns JSON objects. StarRocks stores both columns as JSON text.
  defp object(%{} = map), do: map

  defp object(text) when is_binary(text) do
    case Jason.decode(text) do
      {:ok, %{} = map} -> map
      _ -> nil
    end
  end

  defp object(_), do: nil

  defp timestamp(stamp) do
    case DateTime.from_iso8601(stamp) do
      {:ok, date, _} ->
        {:ok, date}

      {:error, :missing_offset} ->
        with {:ok, naive} <- NaiveDateTime.from_iso8601(stamp), do: DateTime.from_naive(naive, "Etc/UTC")

      error ->
        error
    end
  end

  defp unsigned(value) when is_binary(value) do
    case Integer.parse(value) do
      {n, ""} when n >= 0 and n <= 18_446_744_073_709_551_615 -> n
      _ -> nil
    end
  end

  defp unsigned(_), do: nil

  defp merge_point(times, point, name) do
    Map.update(times, point.time, point, fn prev ->
      if prev.anchor == point.anchor, do: Map.put(prev, name, point[name]), else: prev
    end)
  end

  defp summary({{partition, agent, key}, times}) do
    [current | earlier] = times |> Map.values() |> Enum.sort_by(& &1.time, :desc)
    previous = List.first(earlier)
    meta = current.metadata

    %{
      name: meta["container_name"] || key,
      agent_id: agent,
      partition: partition,
      cgroup_path: current.tags["cgroup_path"],
      container_id: current.tags["container_id"],
      compose_project: meta["compose_project"],
      compose_service: meta["compose_service"],
      pod_uid: meta["pod_uid"],
      slice: meta["slice"],
      observed_at: DateTime.from_unix!(current.time, :microsecond),
      cpu_cores: rate(current, previous, "workload.cpu.usage_usec", 1),
      memory_bytes: current["workload.memory.current"],
      tasks: current["workload.pids.current"],
      read_bytes_per_second: rate(current, previous, "workload.io.rbytes", 1_000_000),
      write_bytes_per_second: rate(current, previous, "workload.io.wbytes", 1_000_000)
    }
  end

  # CPU is microseconds per microsecond. Subtract integers before division,
  # especially after a busy disk has transferred more than 2^53 bytes.
  defp rate(%{anchor: anchor} = current, %{anchor: anchor} = previous, name, scale) do
    dt = current.time - previous.time
    newer = current[name]
    older = previous[name]

    if dt in 1..@max_interval_us and is_integer(newer) and is_integer(older) and newer >= older do
      (newer - older) * scale / dt
    end
  end

  defp rate(_, _, _, _), do: nil
end
