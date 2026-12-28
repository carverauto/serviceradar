defmodule ServiceRadar.TelemetryWriter.StateConsumer do
  @moduledoc """
  Supervised JetStream pull consumer for `STATE_V1` envelopes.

  Polls all configured shared durables and per-block leased durables (defaulting
  to `StateStreamSpec.all_durable_specs/0`), acquires or renews the fenced block
  lease via `LeaseManager` before pulling from any leased durable, verifies
  authoritative ownership before invoking `StateOwners.Router.route/2`, and
  sends `+ACK` on `{:ok, _}` or `-NAK` on `{:error, _}`. Gracefully stays idle
  and retries when NATS is unavailable.
  """

  use GenServer

  alias ServiceRadar.NATS.Connection
  alias ServiceRadar.TelemetryWriter.StateOwners.LeaseManager
  alias ServiceRadar.TelemetryWriter.StateOwners.Router
  alias ServiceRadar.TelemetryWriter.StateStreamSpec

  require Logger

  @default_pull_interval_ms 500
  @default_max_idle_interval_ms 5_000
  @default_lease_held_backoff_ms 5_000
  @default_retry_ms 5_000
  @default_batch_size 64
  @default_edge_batch_size 128
  @default_expires_ms 2_000
  @default_max_concurrency 6
  @stream StateStreamSpec.state_stream_name()

  defstruct [
    :connect_fun,
    :route_fun,
    :lease_manager,
    :holder_id,
    :durables,
    :batch_size,
    :expires_ms,
    :pull_interval_ms,
    :retry_ms,
    edge_batch_size: @default_edge_batch_size,
    max_idle_interval_ms: @default_max_idle_interval_ms,
    lease_held_backoff_ms: @default_lease_held_backoff_ms,
    max_concurrency: @default_max_concurrency,
    polling: %{},
    priority_waiting: :queue.new(),
    waiting: :queue.new(),
    idle_streaks: %{},
    acked: 0,
    nacked: 0
  ]

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  @doc "Returns consumer counters."
  @spec stats(GenServer.server()) :: map()
  def stats(server \\ __MODULE__), do: GenServer.call(server, :stats)

  @doc """
  Returns the durable specs configured for `server` (shared and per-block leased).
  """
  @spec durables(GenServer.server()) :: [map()]
  def durables(server \\ __MODULE__), do: GenServer.call(server, :durables)

  @doc """
  Processes a single pulled JetStream message, routing it through `route_fun`
  and invoking `ack_fun.("+ACK")` on `{:ok, _}` or `ack_fun.("-NAK")` on
  `{:error, _}`.
  """
  @spec handle_delivery(map(), (String.t() -> any()), keyword()) ::
          {:ok, map()} | {:error, term()}
  def handle_delivery(%{body: body} = msg, ack_fun, opts \\ [])
      when is_binary(body) and is_function(ack_fun, 1) do
    route_fun = Keyword.get(opts, :route_fun, &Router.route/2)
    lease_manager = Keyword.get(opts, :lease_manager, LeaseManager)
    holder_id = Keyword.get(opts, :holder_id, LeaseManager.default_holder_id())
    base_route_opts = Keyword.get(opts, :route_opts, [])

    result =
      with {:ok, route_opts} <-
             prepare_route_opts(body, lease_manager, holder_id, opts, base_route_opts) do
        route_fun.(body, route_opts)
      end

    case result do
      {:ok, _} = ok ->
        case ack_fun.("+ACK") do
          {:error, _} = error -> error
          _ -> ok
        end

      {:error, reason} = err ->
        Logger.debug("StateConsumer nacking STATE_V1 message",
          topic: Map.get(msg, :topic),
          reason: inspect(reason)
        )

        ack_fun.("-NAK")
        err
    end
  end

  @impl true
  def init(opts) do
    durables =
      opts
      |> Keyword.get_lazy(:durables, &StateStreamSpec.all_durable_specs/0)
      |> Enum.map(&normalize_durable/1)
      |> Enum.uniq_by(& &1.durable_name)

    max_concurrency =
      opts
      |> Keyword.get(
        :max_concurrency,
        :serviceradar_core
        |> Application.get_env(__MODULE__, [])
        |> Keyword.get(:max_concurrency, @default_max_concurrency)
      )
      |> normalize_max_concurrency()

    state = %__MODULE__{
      connect_fun: Keyword.get(opts, :connect_fun, &Connection.get/0),
      route_fun: Keyword.get(opts, :route_fun, &Router.route/2),
      lease_manager: Keyword.get(opts, :lease_manager, LeaseManager),
      holder_id: Keyword.get(opts, :holder_id, LeaseManager.default_holder_id()),
      durables: durables,
      batch_size: Keyword.get(opts, :batch_size, @default_batch_size),
      edge_batch_size: Keyword.get(opts, :edge_batch_size, @default_edge_batch_size),
      expires_ms: Keyword.get(opts, :expires_ms, @default_expires_ms),
      pull_interval_ms: Keyword.get(opts, :pull_interval_ms, @default_pull_interval_ms),
      max_idle_interval_ms:
        Keyword.get(opts, :max_idle_interval_ms, @default_max_idle_interval_ms),
      lease_held_backoff_ms:
        Keyword.get(opts, :lease_held_backoff_ms, @default_lease_held_backoff_ms),
      retry_ms: Keyword.get(opts, :retry_ms, @default_retry_ms),
      max_concurrency: max_concurrency
    }

    if Keyword.get(opts, :poll_on_boot, true) do
      send(self(), :poll)
    end

    {:ok, state}
  end

  @impl true
  def handle_call(:stats, _from, state) do
    {:reply, %{acked: state.acked, nacked: state.nacked}, state}
  end

  def handle_call(:durables, _from, state) do
    {:reply, state.durables, state}
  end

  @impl true
  def handle_info(:poll, state) do
    {shared, leased} = Enum.split_with(state.durables, &(Map.get(&1, :mode) != :leased_block))

    {:noreply,
     start_pulls(%{
       state
       | priority_waiting: :queue.from_list(shared),
         waiting: :queue.from_list(leased)
     })}
  end

  def handle_info({:ready, spec}, state) do
    next =
      if Map.get(spec, :mode) == :leased_block do
        %{state | waiting: :queue.in(spec, state.waiting)}
      else
        %{state | priority_waiting: :queue.in(spec, state.priority_waiting)}
      end

    {:noreply, start_pulls(next)}
  end

  def handle_info({ref, :offline}, state) when is_map_key(state.polling, ref) do
    Process.demonitor(ref, [:flush])
    {spec, polling} = Map.pop!(state.polling, ref)
    Process.send_after(self(), {:ready, spec}, state.retry_ms)
    {:noreply, start_pulls(%{state | polling: polling})}
  end

  def handle_info({ref, :lease_held}, state) when is_map_key(state.polling, ref) do
    Process.demonitor(ref, [:flush])
    {spec, polling} = Map.pop!(state.polling, ref)
    Process.send_after(self(), {:ready, spec}, state.lease_held_backoff_ms)
    {:noreply, start_pulls(%{state | polling: polling})}
  end

  def handle_info({ref, {acked, nacked}}, state) when is_map_key(state.polling, ref) do
    Process.demonitor(ref, [:flush])
    {spec, polling} = Map.pop!(state.polling, ref)

    {priority_waiting, idle_streaks} =
      if acked > 0 do
        {:queue.in(spec, state.priority_waiting),
         Map.delete(state.idle_streaks, spec.durable_name)}
      else
        {delay, next_streaks} = idle_delay(spec, nacked, state)
        Process.send_after(self(), {:ready, spec}, delay)
        {state.priority_waiting, next_streaks}
      end

    {:noreply,
     start_pulls(%{
       state
       | polling: polling,
         priority_waiting: priority_waiting,
         idle_streaks: idle_streaks,
         acked: state.acked + acked,
         nacked: state.nacked + nacked
     })}
  end

  def handle_info({:DOWN, ref, :process, _pid, _reason}, state)
      when is_map_key(state.polling, ref) do
    {spec, polling} = Map.pop!(state.polling, ref)
    Process.send_after(self(), {:ready, spec}, state.retry_ms)
    {:noreply, start_pulls(%{state | polling: polling})}
  end

  def handle_info(_other, state), do: {:noreply, state}

  defp start_pulls(state) when map_size(state.polling) >= state.max_concurrency, do: state

  defp start_pulls(state) do
    case :queue.out(state.priority_waiting) do
      {{:value, spec}, rest} ->
        start_pull(spec, %{state | priority_waiting: rest})

      {:empty, _} ->
        case :queue.out(state.waiting) do
          {:empty, _} -> state
          {{:value, spec}, rest} -> start_pull(spec, %{state | waiting: rest})
        end
    end
  end

  defp start_pull(spec, state) do
    opts =
      Map.take(state, [
        :route_fun,
        :lease_manager,
        :holder_id,
        :batch_size,
        :edge_batch_size,
        :expires_ms
      ])

    connect = state.connect_fun

    task =
      Task.async(fn ->
        try do
          case connect.() do
            {:ok, conn} -> poll_durable(conn, spec, opts)
            {:error, _} -> :offline
          end
        rescue
          error ->
            Logger.warning("State pull failed", durable: spec.durable_name, error: inspect(error))
            {0, 0}
        catch
          :exit, _ -> {0, 0}
        end
      end)

    start_pulls(%{state | polling: Map.put(state.polling, task.ref, spec)})
  end

  defp poll_durable(conn, %{mode: :leased_block, family: family, block: block} = spec, state)
       when is_integer(block) do
    case LeaseManager.acquire(family, block,
           server: state.lease_manager,
           holder_id: state.holder_id
         ) do
      {:ok, lease} ->
        fetch_batch(conn, spec.durable_name, state, lease, false)

      {:error, reason} ->
        Logger.debug("StateConsumer skipping leased durable without ownership",
          durable: spec.durable_name,
          family: family,
          block: block,
          reason: inspect(reason)
        )

        case reason do
          {:lease_held, _} -> :lease_held
          :lease_conflict -> :lease_held
          _ -> {0, 0}
        end
    end
  end

  defp poll_durable(conn, %{durable_name: durable_name} = spec, state) do
    edge = Map.get(spec, :family) == "edge_record_ledger" and state.route_fun == (&Router.route/2)
    fetch_batch(conn, durable_name, state, nil, edge)
  end

  defp fetch_batch(conn, durable, state, preacquired_lease, edge) do
    inbox = "_INBOX.state_v1.#{durable}.#{Ash.UUIDv7.generate()}"
    request_subject = "$JS.API.CONSUMER.MSG.NEXT.#{@stream}.#{durable}"

    batch =
      cond do
        preacquired_lease -> 1
        edge -> state.edge_batch_size
        true -> state.batch_size
      end

    payload =
      Jason.encode!(%{
        batch: batch,
        expires: state.expires_ms * 1_000_000,
        no_wait: true
      })

    case Gnat.sub(conn, self(), inbox) do
      {:ok, sid} ->
        try do
          case Gnat.pub(conn, request_subject, payload, reply_to: inbox) do
            :ok ->
              if edge do
                messages = collect_edge(batch, [])
                results = Router.route_edge_batch(Enum.map(messages, & &1.body))

                messages
                |> Enum.zip(results)
                |> Enum.reduce({0, 0}, fn {msg, ok}, {a, n} ->
                  case Gnat.pub(conn, msg.reply_to, if(ok, do: "+ACK", else: "-NAK")) do
                    :ok when ok -> {a + 1, n}
                    _ -> {a, n + 1}
                  end
                end)
              else
                drain_messages(conn, state, preacquired_lease, 0, 0)
              end

            _ ->
              {0, 0}
          end
        after
          Gnat.unsub(conn, sid)
        end

      _ ->
        {0, 0}
    end
  end

  defp collect_edge(0, acc), do: Enum.reverse(acc)

  defp collect_edge(left, acc) do
    receive do
      {:msg, %{reply_to: reply, body: _} = msg} when is_binary(reply) and reply != "" ->
        collect_edge(left - 1, [msg | acc])

      {:msg, _status} ->
        Enum.reverse(acc)
    after
      100 -> Enum.reverse(acc)
    end
  end

  defp drain_messages(_conn, state, lease, acked, nacked)
       when (not is_nil(lease) and acked + nacked > 0) or acked + nacked >= state.batch_size,
       do: {acked, nacked}

  defp drain_messages(conn, state, lease, acked, nacked) do
    receive do
      {:msg, %{reply_to: reply_to} = msg} when is_binary(reply_to) and reply_to != "" ->
        ack_fun = fn signal -> Gnat.pub(conn, reply_to, signal) end

        delivery_opts =
          maybe_put_lease(
            [
              route_fun: state.route_fun,
              lease_manager: state.lease_manager,
              holder_id: state.holder_id
            ],
            lease
          )

        case handle_delivery(msg, ack_fun, delivery_opts) do
          {:ok, _} -> drain_messages(conn, state, lease, acked + 1, nacked)
          {:error, _} -> drain_messages(conn, state, lease, acked, nacked + 1)
        end

      {:msg, _status_msg} ->
        {acked, nacked}
    after
      100 ->
        {acked, nacked}
    end
  end

  defp prepare_route_opts(body, lease_manager, holder_id, opts, base_opts) do
    case Router.decode_state_input(body) do
      {:ok, %{family: family} = envelope} ->
        if family in Router.block_leased_families() do
          block = Map.get(envelope, :block) || 0
          build_leased_route_opts(family, block, lease_manager, holder_id, opts, base_opts)
        else
          {:ok, base_opts}
        end

      _ ->
        {:ok, base_opts}
    end
  end

  defp build_leased_route_opts(family, block, lease_manager, holder_id, opts, base_opts) do
    lookup_fn =
      Keyword.get(opts, :lease_lookup_fn) ||
        fn fam, blk -> LeaseManager.verify_current(fam, blk, server: lease_manager) end

    lease_result =
      case Keyword.get(opts, :lease) do
        %{family: ^family, block: ^block} = preacquired -> {:ok, preacquired}
        _ -> LeaseManager.acquire(family, block, server: lease_manager, holder_id: holder_id)
      end

    case lease_result do
      {:ok, lease} ->
        {:ok,
         base_opts
         |> Keyword.put(:lease, lease)
         |> Keyword.put(:lease_lookup_fn, lookup_fn)}

      {:error, _} = err ->
        err
    end
  end

  defp idle_delay(%{mode: :leased_block, durable_name: durable_name}, 0, state) do
    base = state.pull_interval_ms || @default_pull_interval_ms
    cap = max(state.max_idle_interval_ms || @default_max_idle_interval_ms, base)
    streak = Map.get(state.idle_streaks, durable_name, 0) + 1
    factor = Bitwise.bsl(1, min(streak - 1, 4))
    {min(base * factor, cap), Map.put(state.idle_streaks, durable_name, streak)}
  end

  defp idle_delay(_spec, _nacked, state) do
    {state.pull_interval_ms || @default_pull_interval_ms, state.idle_streaks}
  end

  defp normalize_durable(%{durable_name: _} = spec), do: spec

  defp normalize_durable(name) when is_binary(name) do
    %{durable_name: name, mode: :shared, family: nil, block: nil}
  end

  defp maybe_put_lease(opts, nil), do: opts
  defp maybe_put_lease(opts, lease), do: Keyword.put(opts, :lease, lease)

  defp normalize_max_concurrency(value) when is_integer(value) and value >= 1, do: value
  defp normalize_max_concurrency(_), do: @default_max_concurrency
end
