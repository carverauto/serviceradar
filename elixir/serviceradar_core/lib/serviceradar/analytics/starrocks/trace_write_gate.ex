defmodule ServiceRadar.Analytics.StarRocks.TraceWriteGate do
  @moduledoc """
  Bounded cluster-wide pause gate for StarRocks `otel_traces` span loads during
  the final cutover of `ServiceRadar.Analytics.StarRocks.TraceTableOnlineMigration`.

  Normal span batches execute two atomic operations on a node-local `:atomics`
  array with zero database or network overhead:

    1. Increment the node's in-flight span load counter.
    2. Read the node's monotonic `pause_until_ms` deadline.

  If the current monotonic time is before `pause_until_ms`, `with_write/1`
  decrements the counter and immediately returns `{:error, :trace_migration_paused}`
  without invoking the load function, causing EventWriter to NAK the JetStream
  batch with backoff so NATS retains and redelivers the spans once the swap
  completes.

  Incrementing `in_flight` before reading `pause_until_ms` (and setting
  `pause_until_ms` via atomic exchange before polling `in_flight` to zero)
  establishes a Dekker-safe barrier: once `pause_cluster/2` succeeds and
  `drain_cluster/2` sees `in_flight == 0` on every connected node, no span load
  is executing and none can start until `resume_cluster/1` runs or the bounded
  deadline expires automatically (preventing a migrator crash from stranding
  ingest).
  """

  require Logger

  @state_key {__MODULE__, :state}
  @pause_until_slot 1
  @in_flight_slot 2
  # Erlang monotonic time can be negative, so 0 is not "unpaused".
  @min_signed_64 -0x8000000000000000
  @default_drain_poll_ms 50
  @default_rpc_timeout_ms 5_000

  @doc """
  Runs `fun` guarded by this node's trace write gate.

  Returns `{:error, :trace_migration_paused}` without invoking `fun` when the
  node is paused.
  """
  @spec with_write((-> result)) :: result | {:error, :trace_migration_paused}
        when result: term()
  def with_write(fun) when is_function(fun, 0) do
    ref = state()
    _ = :atomics.add_get(ref, @in_flight_slot, 1)

    if paused_ref?(ref) do
      _ = :atomics.sub_get(ref, @in_flight_slot, 1)
      {:error, :trace_migration_paused}
    else
      try do
        fun.()
      after
        _ = :atomics.sub_get(ref, @in_flight_slot, 1)
      end
    end
  end

  @doc """
  Pauses warehouse span loads on this node for `duration_ms` monotonic
  milliseconds. The pause auto-expires once the deadline passes.

  `opts`: `:now_ms`, the monotonic millisecond the pause starts at (default:
  the current monotonic time).
  """
  @spec pause_local(pos_integer(), keyword()) :: :ok
  def pause_local(duration_ms, opts \\ []) when is_integer(duration_ms) and duration_ms > 0 do
    ref = state()
    now_ms = Keyword.get_lazy(opts, :now_ms, fn -> System.monotonic_time(:millisecond) end)
    deadline = now_ms + duration_ms
    _ = :atomics.exchange(ref, @pause_until_slot, deadline)
    :ok
  end

  @doc "Immediately clears any active trace write pause on this node."
  @spec resume_local() :: :ok
  def resume_local do
    ref = state()
    _ = :atomics.exchange(ref, @pause_until_slot, @min_signed_64)
    :ok
  end

  @doc """
  Whether warehouse span loads are paused on this node at monotonic
  millisecond `now_ms` (default: the current monotonic time).
  """
  @spec paused?(integer() | nil) :: boolean()
  def paused?(now_ms \\ nil), do: paused_ref?(state(), now_ms)

  @doc "Number of warehouse span loads currently in flight on this node."
  @spec in_flight_local() :: non_neg_integer()
  def in_flight_local, do: max(:atomics.add_get(state(), @in_flight_slot, 0), 0)

  @doc """
  Pauses warehouse span loads across `nodes` (default `[node() | Node.list()]`)
  for `duration_ms`.

  Fails closed: if any node fails to acknowledge the pause, immediately resumes
  all nodes and returns `{:error, {:trace_write_gate_pause_failed, failures}}`.
  """
  @spec pause_cluster(pos_integer(), keyword()) :: :ok | {:error, term()}
  def pause_cluster(duration_ms, opts \\ []) when is_integer(duration_ms) and duration_ms > 0 do
    nodes = cluster_nodes(opts)
    rpc_timeout = Keyword.get(opts, :rpc_timeout_ms, min(duration_ms, @default_rpc_timeout_ms))
    multicall = Keyword.get(opts, :multicall, &default_multicall/5)

    results = multicall.(nodes, __MODULE__, :pause_local, [duration_ms], rpc_timeout)

    failures =
      nodes
      |> Enum.zip(results)
      |> Enum.reject(&match?({_node, {:ok, :ok}}, &1))

    if failures == [] do
      :ok
    else
      _ = resume_cluster(Keyword.put(opts, :nodes, nodes))
      {:error, {:trace_write_gate_pause_failed, failures}}
    end
  end

  @doc """
  Waits up to `timeout_ms` for `in_flight_local/0` to reach `0` on every node in
  `nodes` (default `[node() | Node.list()]`).

  Returns `:ok` once drained, `{:error, :pause_bound_exceeded}` if the deadline
  elapses with writes still in flight, or `{:error, {:trace_write_gate_drain_failed, failures}}`
  if a node stops answering RPCs.
  """
  @spec drain_cluster(non_neg_integer(), keyword()) :: :ok | {:error, term()}
  def drain_cluster(timeout_ms, opts \\ []) when is_integer(timeout_ms) and timeout_ms >= 0 do
    nodes = cluster_nodes(opts)
    poll_ms = Keyword.get(opts, :poll_ms, @default_drain_poll_ms)
    sleep = Keyword.get(opts, :sleep, &Process.sleep/1)
    monotonic_ms = Keyword.get(opts, :monotonic_ms, fn -> System.monotonic_time(:millisecond) end)
    multicall = Keyword.get(opts, :multicall, &default_multicall/5)
    deadline = monotonic_ms.() + timeout_ms

    do_drain(nodes, deadline, poll_ms, sleep, monotonic_ms, multicall)
  end

  @doc """
  Resumes warehouse span loads across `nodes` (default `[node() | Node.list()]`).

  Best-effort on remote RPC failures (each node's bounded pause deadline still
  auto-expires locally).
  """
  @spec resume_cluster(keyword()) :: :ok
  def resume_cluster(opts \\ []) do
    nodes = cluster_nodes(opts)
    rpc_timeout = Keyword.get(opts, :rpc_timeout_ms, @default_rpc_timeout_ms)
    multicall = Keyword.get(opts, :multicall, &default_multicall/5)

    results = multicall.(nodes, __MODULE__, :resume_local, [], rpc_timeout)

    failures =
      nodes
      |> Enum.zip(results)
      |> Enum.reject(&match?({_node, {:ok, :ok}}, &1))

    if failures != [] do
      Logger.warning(
        "TraceWriteGate resume_cluster failed on some nodes (deadlines will auto-expire): #{inspect(failures)}"
      )
    end

    :ok
  end

  defp do_drain(nodes, deadline, poll_ms, sleep, monotonic_ms, multicall) do
    remaining = deadline - monotonic_ms.()
    rpc_timeout = min(max(remaining, 100), @default_rpc_timeout_ms)
    results = multicall.(nodes, __MODULE__, :in_flight_local, [], rpc_timeout)

    paired = Enum.zip(nodes, results)

    failures =
      Enum.reject(paired, fn
        {_node, {:ok, count}} when is_integer(count) and count >= 0 -> true
        _ -> false
      end)

    cond do
      failures != [] ->
        {:error, {:trace_write_gate_drain_failed, failures}}

      Enum.all?(paired, &match?({_node, {:ok, 0}}, &1)) ->
        :ok

      monotonic_ms.() >= deadline ->
        {:error, :pause_bound_exceeded}

      true ->
        sleep.(min(poll_ms, max(deadline - monotonic_ms.(), 1)))
        do_drain(nodes, deadline, poll_ms, sleep, monotonic_ms, multicall)
    end
  end

  defp paused_ref?(ref, now_ms \\ nil) do
    (now_ms || System.monotonic_time(:millisecond)) < :atomics.add_get(ref, @pause_until_slot, 0)
  end

  defp cluster_nodes(opts) do
    Keyword.get_lazy(opts, :nodes, fn -> [node() | Node.list()] end)
  end

  defp default_multicall(nodes, mod, fun, args, timeout) do
    :erpc.multicall(nodes, mod, fun, args, timeout)
  end

  defp state do
    case :persistent_term.get(@state_key, nil) do
      nil ->
        :global.trans({@state_key, self()}, &install/0, [node()])

      ref ->
        ref
    end
  end

  defp install do
    case :persistent_term.get(@state_key, nil) do
      nil ->
        ref = :atomics.new(2, signed: true)
        :atomics.put(ref, @pause_until_slot, @min_signed_64)
        :atomics.put(ref, @in_flight_slot, 0)
        :persistent_term.put(@state_key, ref)
        ref

      ref ->
        ref
    end
  end
end
