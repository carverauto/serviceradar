# Shared by both bench nodes: delay histograms, process usage and the HTTP
# endpoint the measuring job reads. Loaded with Code.require_file, never compiled
# into a release.

defmodule UplinkBench.Histogram do
  @moduledoc """
  Delay buckets in milliseconds. The bounds are the same as in
  go/tools/camera-uplink-bench/meter, which compares the two; a delay equal to a
  bound belongs to that bound's bucket.
  """

  @bounds_ms [1, 2, 3, 5, 7, 10, 15, 20, 30, 50, 75, 100, 150, 200, 250, 350, 500, 750, 1000, 1500, 2000, 5000]
  @bucket_count length(@bounds_ms) + 1

  def bounds_ms, do: @bounds_ms
  def bucket_count, do: @bucket_count

  for {bound, index} <- Enum.with_index(@bounds_ms, 1) do
    def bucket(delay_us) when delay_us <= unquote(bound * 1000), do: unquote(index)
  end

  def bucket(_delay_us), do: @bucket_count
end

defmodule UplinkBench.Usage do
  @moduledoc """
  CPU time and memory of this node. `UPLINK_ACCOUNTING=cgroup` reads the
  container's own cgroup, the numbers its limits apply to; `process` reads this
  VM only, for a run where several components share one cgroup.
  """

  def read do
    case System.get_env("UPLINK_ACCOUNTING", "process") do
      "cgroup" -> {cgroup_cpu_us(), cgroup_memory_bytes()}
      "process" -> {process_cpu_us(), process_memory_bytes()}
    end
  end

  def cpu_model do
    "/proc/cpuinfo" |> File.read!() |> field(~r/^model name\s*:\s*(.+)$/m)
  end

  defp process_cpu_us do
    {total_ms, _since_last} = :erlang.statistics(:runtime)
    total_ms * 1000
  end

  defp process_memory_bytes do
    kib = "/proc/self/status" |> File.read!() |> field(~r/^VmRSS:\s+(\d+) kB$/m)
    String.to_integer(kib) * 1024
  end

  defp cgroup_cpu_us do
    "/sys/fs/cgroup/cpu.stat" |> File.read!() |> field(~r/^usage_usec (\d+)$/m) |> String.to_integer()
  end

  defp cgroup_memory_bytes do
    current = "/sys/fs/cgroup/memory.current" |> File.read!() |> String.trim() |> String.to_integer()
    inactive = "/sys/fs/cgroup/memory.stat" |> File.read!() |> field(~r/^inactive_file (\d+)$/m)
    current - String.to_integer(inactive)
  end

  defp field(text, pattern) do
    [_line, value] = Regex.run(pattern, text)
    value
  end
end

defmodule UplinkBench.StatsPlug do
  @moduledoc false

  @behaviour Plug

  import Plug.Conn

  alias UplinkBench.Histogram
  alias UplinkBench.Usage

  @impl true
  def init(opts), do: opts

  @impl true
  def call(%Plug.Conn{path_info: ["clock"]} = conn, _opts) do
    send_resp(conn, 200, Integer.to_string(System.os_time(:microsecond)))
  end

  def call(%Plug.Conn{path_info: ["stats"]} = conn, opts) do
    {cpu_us, memory_bytes} = Usage.read()

    body =
      Map.merge(
        %{
          component: Keyword.fetch!(opts, :component),
          time_us: System.os_time(:microsecond),
          cpu_us: cpu_us,
          memory_bytes: memory_bytes,
          schedulers: System.schedulers_online(),
          cpu_model: Usage.cpu_model(),
          delay_bounds_ms: Histogram.bounds_ms()
        },
        Keyword.fetch!(opts, :sections).()
      )

    conn |> put_resp_content_type("application/json") |> send_resp(200, Jason.encode!(body))
  end

  def call(conn, _opts), do: send_resp(conn, 404, "")
end

defmodule UplinkBench.Node do
  @moduledoc """
  Keeps the bench node's supervision tree alive and stops the VM when it dies, so
  a broken node fails the run instead of answering with stale numbers.
  """

  def run!(component, children, sections) do
    # The level the releases run at; the default would log every pipeline step.
    Logger.configure(level: :info)
    port = "UPLINK_STATS_PORT" |> System.fetch_env!() |> String.to_integer()
    stats = {Bandit, plug: {UplinkBench.StatsPlug, component: component, sections: sections}, port: port}
    caller = self()

    {_pid, ref} =
      spawn_monitor(fn ->
        {:ok, supervisor} = Supervisor.start_link(children ++ [stats], strategy: :one_for_all, max_restarts: 0)
        send(caller, :uplink_node_started)
        halt_when_down(supervisor)
      end)

    receive do
      :uplink_node_started -> IO.puts("uplink-bench #{component} ready")
      {:DOWN, ^ref, :process, _pid, reason} -> raise "#{component} did not start: #{inspect(reason)}"
    end
  end

  defp halt_when_down(supervisor) do
    Process.flag(:trap_exit, true)

    receive do
      {:EXIT, ^supervisor, reason} ->
        IO.puts(:stderr, "uplink-bench node stopped: #{inspect(reason)}")
        System.halt(1)
    end
  end
end
