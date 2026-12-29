defmodule ServiceRadarWebNGWeb.DeviceLive.WorkloadComponents do
  @moduledoc false
  use ServiceRadarWebNGWeb, :html

  attr(:rows, :list, required: true)
  attr(:timezone, :string, required: true)
  attr(:device_uid, :string, required: true)

  def workload_table(assigns) do
    ~H"""
    <div :if={@rows != []} class="overflow-x-auto">
      <table class="table table-sm tabular-nums text-right" id={"device-#{@device_uid}-workloads"}>
        <caption class="sr-only">
          Recent CPU, memory, task count and disk throughput by workload
        </caption>
        <thead>
          <tr>
            <th class="text-left">Workload</th>
            <th>CPU cores</th>
            <th>Memory</th>
            <th>Tasks</th>
            <th>Disk read</th>
            <th>Disk write</th>
            <th>Sampled</th>
          </tr>
        </thead>
        <tbody>
          <tr :for={{row, index} <- Enum.with_index(@rows)}>
            <th scope="row" class="text-left max-w-xs">
              <div class="truncate font-mono font-medium" title={row.name}>{row.name}</div>
              <div class="text-xs font-normal text-sr-muted break-all">{context(row)}</div>
            </th>
            <td>{cores(row.cpu_cores)}</td>
            <td>{bytes(row.memory_bytes)}</td>
            <td>{row.tasks || "—"}</td>
            <td>{bytes(row.read_bytes_per_second, "/s")}</td>
            <td>{bytes(row.write_bytes_per_second, "/s")}</td>
            <td>
              <.user_time
                id={"device-#{@device_uid}-workload-time-#{index}"}
                value={row.observed_at}
                timezone={@timezone}
                style={:compact}
                fallback=""
              />
            </td>
          </tr>
        </tbody>
      </table>
      <p class="px-4 py-2 text-xs text-sr-muted">
        Rates need two samples from the same instance. A dash means the reading is unavailable.
      </p>
    </div>
    """
  end

  defp context(row) do
    component =
      [row.compose_project, row.compose_service]
      |> Enum.filter(&is_binary/1)
      |> Enum.join(" / ")

    [component, row.container_id && String.slice(row.container_id, 0, 12), row.agent_id]
    |> Enum.reject(&(&1 in [nil, ""]))
    |> Enum.join(" · ")
  end

  defp cores(nil), do: "—"
  defp cores(value) when value > 0 and value < 0.01, do: "<0.01"
  defp cores(value), do: :erlang.float_to_binary(value, decimals: 2)

  defp bytes(value, suffix \\ "")
  defp bytes(nil, _suffix), do: "—"

  defp bytes(value, suffix) do
    {n, unit} = scale(value, ["B", "KiB", "MiB", "GiB", "TiB", "PiB"])
    "#{Float.round(n * 1.0, 1)} #{unit}#{suffix}"
  end

  defp scale(n, [_ | [_ | _] = rest]) when n >= 1024, do: scale(n / 1024, rest)
  defp scale(n, [unit | _]), do: {n, unit}
end
