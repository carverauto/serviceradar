defmodule ServiceRadar.TelemetryWriter.HealthRegistry do
  @moduledoc """
  Tracks heartbeats published by every `serviceradar-telemetry-writer` replica
  and computes cluster ingestion health (add-rust-telemetry-writer task 6.8).

  Heartbeats are the `ReplicaHealthReport` JSON the writer publishes on
  `serviceradar.telemetry_writer.health.>` (`REPLICA_HEALTH_SUBJECT` and
  `HealthProbeState::report` in `rust/telemetry-writer/src/worker/`):
  `replica_id`, `ready`, `cutover_open`, `shutting_down`,
  `reported_at_unix_ms`, `leaf_source_messages`, a `workers` array and a
  `snapshots` array of `SnapshotHealth` entries (`name`, `ready`, `version`,
  `age_ms`, `rejected_version`, `rejected_reason`).

  Cluster ingestion is reported unhealthy when zero non-stale replicas are
  ready or a required durable is missing from the ready replicas' lag reports.

  The GenServer drops replicas silent for longer than `stale_after_ms` every
  `prune_interval_ms`.
  """

  use GenServer

  alias ServiceRadar.TelemetryWriter.NatsSubscription

  @default_heartbeat_subject ServiceRadar.TelemetryWriter.StateStreamSpec.health_delivery_subject()
  @default_stale_after_ms 90_000
  @default_prune_interval_ms 30_000

  @seasonal "serviceradar.telemetry_writer.seasonal"

  defstruct [
    :conn,
    :sid,
    :subscribe_fun,
    :connect_fun,
    :clock_fun,
    rpc_subject: @seasonal,
    required_streams: [],
    shared_streams: [],
    cutover_open: false,
    stale_after_ms: @default_stale_after_ms,
    prune_interval_ms: @default_prune_interval_ms,
    replicas: %{}
  ]

  @doc "JetStream delivery subject for writer heartbeats."
  @spec heartbeat_subject() :: String.t()
  def heartbeat_subject, do: @default_heartbeat_subject

  @doc "Default TTL after which a silent replica is considered stale."
  @spec default_stale_after_ms() :: pos_integer()
  def default_stale_after_ms, do: @default_stale_after_ms

  @doc "Creates a pure registry state map/struct for unit testing or GenServer use."
  @spec new(keyword()) :: %__MODULE__{}
  def new(opts \\ []) do
    %__MODULE__{
      conn: Keyword.get(opts, :conn),
      subscribe_fun: Keyword.get(opts, :subscribe_fun),
      connect_fun: Keyword.get(opts, :connect_fun),
      clock_fun: Keyword.get(opts, :clock_fun, fn -> System.system_time(:millisecond) end),
      required_streams: inventory(opts, true),
      shared_streams: inventory(opts, false),
      stale_after_ms: Keyword.get(opts, :stale_after_ms, @default_stale_after_ms),
      prune_interval_ms: Keyword.get(opts, :prune_interval_ms, @default_prune_interval_ms),
      replicas: %{}
    }
  end

  defp inventory(opts, open) do
    opts
    |> Keyword.get_lazy(:required_streams, fn -> ServiceRadar.TelemetryWriter.StateStreamSpec.writer_durables(open) end)
    |> normalize_string_list()
  end

  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @doc "Records a replica heartbeat on the named GenServer."
  @spec record(String.t(), map(), GenServer.server()) :: :ok
  def record(replica_id, payload, server \\ __MODULE__)
      when is_binary(replica_id) and is_map(payload) do
    GenServer.cast(server, {:heartbeat, replica_id, payload})
  end

  @doc "Returns the computed cluster health report from the named GenServer."
  @spec summary(keyword(), GenServer.server()) :: map()
  def summary(opts \\ [], server \\ __MODULE__) do
    GenServer.call(server, {:summary, opts})
  end

  @doc "Records a replica heartbeat into a pure registry struct."
  @spec record_heartbeat(%__MODULE__{}, String.t(), map(), integer() | nil) :: %__MODULE__{}
  def record_heartbeat(%__MODULE__{} = state, replica_id, payload, now_ms \\ nil)
      when is_binary(replica_id) and replica_id != "" and is_map(payload) do
    seen_at_ms = now_ms || state.clock_fun.()

    shutting_down? = fetch(payload, :shutting_down, false) == true
    snapshots = normalize_snapshots(fetch(payload, :snapshots, []))
    workers = normalize_workers(fetch(payload, :workers, []))

    entry = %{
      replica_id: replica_id,
      ready: fetch(payload, :ready, false) == true and not shutting_down?,
      shutting_down: shutting_down?,
      nats_ok: fetch(payload, :nats_ok, nil),
      snapshots_ok: fetch(payload, :snapshots_ok, nil),
      store_ready: fetch(payload, :store_ready, nil),
      bindings_ok: fetch(payload, :bindings_ok, nil),
      readiness_reason: fetch(payload, :readiness_reason, nil),
      cutover_open: fetch(payload, :cutover_open, nil),
      reported_at_ms: non_neg_int(fetch(payload, :reported_at_unix_ms, nil)),
      leaf_source_messages: non_neg_int(fetch(payload, :leaf_source_messages, 0)) || 0,
      worker_count: length(workers),
      ready_workers: Enum.count(workers, &(fetch(&1, :ready, false) == true)),
      snapshots: snapshots,
      unready_snapshots: unready_snapshots(snapshots),
      rejected_snapshots:
        Map.merge(
          rejected_snapshots(snapshots),
          normalize_map(fetch(payload, :rejected_snapshots, %{}))
        ),
      per_dataset_rows: normalize_map(fetch(payload, :per_dataset_rows, %{})),
      unstored: normalize_map(fetch(payload, :unstored, %{})),
      consumer_lag: normalize_map(fetch(payload, :consumer_lag, %{})),
      required_streams: normalize_string_list(fetch(payload, :required_streams, [])),
      active_streams: normalize_string_list(fetch(payload, :active_streams, [])),
      last_seen_at_ms: seen_at_ms
    }

    %{state | replicas: Map.put(state.replicas, replica_id, entry),
              cutover_open: state.cutover_open or entry.cutover_open == true}
  end

  @doc "Removes replicas whose heartbeat is older than `stale_after_ms`."
  @spec prune_stale(%__MODULE__{}, integer() | nil) :: %__MODULE__{}
  def prune_stale(%__MODULE__{} = state, now_ms \\ nil) do
    cutoff = (now_ms || state.clock_fun.()) - state.stale_after_ms

    kept =
      state.replicas
      |> Enum.reject(fn {_id, entry} -> entry.last_seen_at_ms < cutoff end)
      |> Map.new()

    %{state | replicas: kept}
  end

  @doc """
  Computes cluster ingestion health from a registry struct.

  Returns `healthy: false, status: :unhealthy` when zero non-stale replicas are
  ready or when any required stream has no active consumer reported by a ready
  replica.
  """
  @spec cluster_health(%__MODULE__{}, keyword()) :: map()
  def cluster_health(%__MODULE__{} = state, opts \\ []) do
    now_ms = Keyword.get_lazy(opts, :now_ms, state.clock_fun)
    cutoff = now_ms - state.stale_after_ms

    required_streams =
      case Keyword.fetch(opts, :required_streams) do
        {:ok, list} when is_list(list) -> list |> Enum.map(&to_string/1) |> Enum.uniq()
        _ -> if state.cutover_open, do: state.required_streams, else: state.shared_streams
      end

    replicas =
      state.replicas
      |> Map.values()
      |> Enum.sort_by(& &1.replica_id)
      |> Enum.map(fn entry ->
        stale? = entry.last_seen_at_ms < cutoff
        Map.put(entry, :stale, stale?)
      end)

    live_ready = Enum.filter(replicas, &(not &1.stale and &1.ready))

    covered_streams =
      live_ready
      |> Enum.flat_map(fn entry ->
        entry.active_streams ++ Map.keys(entry.consumer_lag)
      end)
      |> MapSet.new(&to_string/1)

    streams_without_consumers = Enum.reject(required_streams, &MapSet.member?(covered_streams, &1))

    healthy? = live_ready != [] and streams_without_consumers == []

    %{
      status: if(healthy?, do: :healthy, else: :unhealthy),
      healthy: healthy?,
      replica_count: length(replicas),
      ready_replicas: length(live_ready),
      required_streams: required_streams,
      streams_without_consumers: streams_without_consumers,
      replicas: replicas,
      checked_at_ms: now_ms
    }
  end

  @impl true
  def init(opts) do
    state = opts |> new() |> NatsSubscription.start(@default_heartbeat_subject)
    schedule_prune(state)
    {:ok, state}
  end

  @impl true
  def handle_cast({:heartbeat, replica_id, payload}, state) do
    {:noreply, record_heartbeat(state, replica_id, payload)}
  end

  @impl true
  def handle_call({:summary, opts}, _from, state) do
    {:reply, cluster_health(state, opts), state}
  end

  @impl true
  def handle_info({:msg, %{topic: @seasonal, reply_to: "_INBOX." <> _ = reply, body: body}}, state) do
    Gnat.pub(state.conn, reply, ServiceRadar.TelemetryWriter.SeasonalLookup.answer(body))
    {:noreply, state}
  end

  def handle_info({:msg, %{topic: @seasonal}}, state), do: {:noreply, state}

  def handle_info({:msg, %{body: body}}, state) do
    with {:ok, %{} = payload} <- Jason.decode(body),
         id when is_binary(id) and id != "" <- fetch(payload, :replica_id, nil) do
      now = state.clock_fun.()
      reported = non_neg_int(fetch(payload, :reported_at_unix_ms, nil)) || now
      {:noreply, record_heartbeat(state, id, payload, min(now, reported))}
    else
      _ -> {:noreply, state}
    end
  end

  def handle_info(:prune, state) do
    schedule_prune(state)
    {:noreply, prune_stale(state)}
  end

  def handle_info(:subscribe, state) do
    {:noreply, NatsSubscription.handle_subscribe(state, @default_heartbeat_subject)}
  end

  def handle_info({:DOWN, _ref, :process, pid, _reason}, state) do
    {:noreply, NatsSubscription.handle_down(state, pid, @default_heartbeat_subject)}
  end

  def handle_info(_other, state), do: {:noreply, state}

  defp schedule_prune(%{prune_interval_ms: ms}) when is_integer(ms) and ms > 0,
    do: Process.send_after(self(), :prune, ms)

  defp schedule_prune(_state), do: :ok

  defp normalize_snapshots(list) when is_list(list) do
    for entry <- list,
        is_map(entry),
        name = fetch(entry, :name, nil),
        is_binary(name),
        into: %{} do
      {name,
       %{
         ready: fetch(entry, :ready, false) == true,
         version: fetch(entry, :version, nil),
         age_ms: fetch(entry, :age_ms, nil),
         rejected_version: fetch(entry, :rejected_version, nil),
         rejected_reason: fetch(entry, :rejected_reason, nil)
       }}
    end
  end

  defp normalize_snapshots(map) when is_map(map) do
    Map.new(map, fn {name, version} ->
      {to_string(name),
       %{ready: true, version: version, age_ms: nil, rejected_version: nil, rejected_reason: nil}}
    end)
  end

  defp normalize_snapshots(_), do: %{}

  defp unready_snapshots(snapshots) do
    for {name, %{ready: false}} <- snapshots, do: name
  end

  defp rejected_snapshots(snapshots) do
    for {name, %{rejected_version: version}} <- snapshots, not is_nil(version), into: %{} do
      {name, version}
    end
  end

  defp normalize_workers(list) when is_list(list), do: Enum.filter(list, &is_map/1)
  defp normalize_workers(_), do: []

  defp non_neg_int(value) when is_integer(value) and value >= 0, do: value
  defp non_neg_int(_), do: nil

  defp normalize_map(value) when is_map(value) do
    Map.new(value, fn {k, v} -> {to_string(k), v} end)
  end

  defp normalize_map(_), do: %{}

  defp normalize_string_list(list) when is_list(list) do
    list
    |> Enum.map(&to_string/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.uniq()
  end

  defp normalize_string_list(_), do: []

  defp fetch(map, key, default) do
    case Map.fetch(map, key) do
      {:ok, value} -> value
      :error -> Map.get(map, Atom.to_string(key), default)
    end
  end
end
