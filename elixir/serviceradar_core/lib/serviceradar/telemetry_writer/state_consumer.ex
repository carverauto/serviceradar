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
  @default_first_receive_timeout_ms 250
  @default_next_receive_timeout_ms 100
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
    :inbox_prefix,
    edge_batch_size: @default_edge_batch_size,
    max_idle_interval_ms: @default_max_idle_interval_ms,
    lease_held_backoff_ms: @default_lease_held_backoff_ms,
    max_concurrency: @default_max_concurrency,
    polling: %{},
    inflight_by_sid: %{},
    conn_pools: %{},
    conn_monitors: %{},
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
      inbox_prefix: Keyword.get_lazy(opts, :inbox_prefix, &generate_inbox_prefix/0),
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

  def handle_call({:register_pull, conn, task_pid}, _from, state) do
    case checkout_slot(conn, task_pid, state) do
      {:ok, inbox, sid, next_state} ->
        {:reply, {:ok, inbox, sid}, next_state}

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  @impl true
  def handle_cast({:unregister_pull, conn, sid, task_pid}, state) do
    {:noreply, release_slot(conn, sid, task_pid, state)}
  end

  @impl true
  def terminate(_reason, state) do
    Enum.each(state.conn_pools, fn {conn, pool} ->
      Enum.each(pool_slots(pool), fn {_idx, _inbox, sid} ->
        safe_unsub(conn, sid)
      end)
    end)

    :ok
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
    {spec, state} = pop_polling(state, ref)
    Process.send_after(self(), {:ready, spec}, state.retry_ms)
    {:noreply, start_pulls(state)}
  end

  def handle_info({ref, :lease_held}, state) when is_map_key(state.polling, ref) do
    Process.demonitor(ref, [:flush])
    {spec, state} = pop_polling(state, ref)
    Process.send_after(self(), {:ready, spec}, state.lease_held_backoff_ms)
    {:noreply, start_pulls(state)}
  end

  def handle_info({ref, {acked, nacked}}, state) when is_map_key(state.polling, ref) do
    Process.demonitor(ref, [:flush])
    {spec, state} = pop_polling(state, ref)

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
       | priority_waiting: priority_waiting,
         idle_streaks: idle_streaks,
         acked: state.acked + acked,
         nacked: state.nacked + nacked
     })}
  end

  def handle_info({:DOWN, ref, :process, pid, _reason}, state)
      when is_map_key(state.polling, ref) do
    {spec, state} = pop_polling(state, ref)
    state = release_slots_for_pid(pid, state)
    Process.send_after(self(), {:ready, spec}, state.retry_ms)
    {:noreply, start_pulls(state)}
  end

  def handle_info({:DOWN, mon_ref, :process, _pid, _reason}, state)
      when is_map_key(state.conn_monitors, mon_ref) do
    {conn, conn_monitors} = Map.pop!(state.conn_monitors, mon_ref)
    {dropped_pool, conn_pools} = Map.pop(state.conn_pools, conn)

    inflight_by_sid =
      case dropped_pool do
        %{in_use: in_use} -> drop_conn_from_inflight(state.inflight_by_sid, in_use, conn_pools)
        _ -> state.inflight_by_sid
      end

    {:noreply,
     %{
       state
       | conn_monitors: conn_monitors,
         conn_pools: conn_pools,
         inflight_by_sid: inflight_by_sid
     }}
  end

  def handle_info({:msg, %{sid: sid} = msg}, state) do
    case lookup_inflight_pid(msg, sid, state) do
      pid when is_pid(pid) ->
        if Process.alive?(pid) do
          send(pid, {:msg, msg})
        else
          nak_stray_message(msg, state)
        end

      nil ->
        nak_stray_message(msg, state)
    end

    {:noreply, state}
  end

  def handle_info({:msg, msg}, state) do
    Logger.debug("StateConsumer received message without sid",
      topic: Map.get(msg, :topic)
    )

    nak_stray_message(msg, state)
    {:noreply, state}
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
      state
      |> Map.take([
        :route_fun,
        :lease_manager,
        :holder_id,
        :batch_size,
        :edge_batch_size,
        :expires_ms
      ])
      |> Map.put(:consumer, self())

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
        lease =
          if Map.get(spec, :family_wide) == true,
            do: Map.put(lease, :family_wide, true),
            else: lease

        fetch_batch(conn, spec.durable_name, state, lease, :single)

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
    mode =
      if state.route_fun == (&Router.route/2) do
        case Map.get(spec, :family) do
          "edge_record_ledger" -> :edge_batch
          "device_snmp_fact" -> :snmp_fact_batch
          _ -> :single
        end
      else
        :single
      end

    fetch_batch(conn, durable_name, state, nil, mode)
  end

  @doc false
  def pull_request_payload(batch) when is_integer(batch) and batch >= 1 do
    # `no_wait: true` without `expires` requests an immediate non-blocking batch:
    # JetStream delivers whatever is currently queued (or a 404 status) and closes
    # the pull request immediately instead of holding it open past the client timeout.
    Jason.encode!(%{batch: batch, no_wait: true})
  end

  defp fetch_batch(conn, durable, state, preacquired_lease, mode) do
    consumer = state.consumer
    request_subject = "$JS.API.CONSUMER.MSG.NEXT.#{@stream}.#{durable}"

    batch =
      cond do
        preacquired_lease -> 1
        mode == :edge_batch -> state.edge_batch_size
        true -> state.batch_size
      end

    payload = pull_request_payload(batch)

    case GenServer.call(consumer, {:register_pull, conn, self()}, 5_000) do
      {:ok, inbox, sid} ->
        try do
          case Gnat.pub(conn, request_subject, payload, reply_to: inbox) do
            :ok ->
              case mode do
                :edge_batch ->
                  process_batch(conn, batch, &Router.route_edge_batch/1)

                :snmp_fact_batch ->
                  process_batch(conn, batch, &Router.route_snmp_fact_batch/1)

                :single ->
                  drain_messages(
                    conn,
                    state,
                    preacquired_lease,
                    0,
                    0,
                    @default_first_receive_timeout_ms
                  )
              end

            _ ->
              {0, 0}
          end
        after
          GenServer.cast(consumer, {:unregister_pull, conn, sid, self()})
        end

      _ ->
        {0, 0}
    end
  end

  defp process_batch(conn, batch, route_batch_fun) do
    messages = collect_batch(batch, [], @default_first_receive_timeout_ms)
    results = route_batch_fun.(Enum.map(messages, & &1.body))

    messages
    |> Enum.zip(results)
    |> Enum.reduce({0, 0}, fn {msg, ok}, {a, n} ->
      case Gnat.pub(conn, msg.reply_to, if(ok, do: "+ACK", else: "-NAK")) do
        :ok when ok -> {a + 1, n}
        _ -> {a, n + 1}
      end
    end)
  end

  defp collect_batch(0, acc, _timeout_ms), do: Enum.reverse(acc)

  defp collect_batch(left, acc, timeout_ms) do
    receive do
      {:msg, %{reply_to: reply, body: _} = msg} when is_binary(reply) and reply != "" ->
        collect_batch(left - 1, [msg | acc], @default_next_receive_timeout_ms)

      {:msg, _status} ->
        Enum.reverse(acc)
    after
      timeout_ms -> Enum.reverse(acc)
    end
  end

  defp drain_messages(_conn, state, lease, acked, nacked, _timeout_ms)
       when (not is_nil(lease) and acked + nacked > 0) or acked + nacked >= state.batch_size,
       do: {acked, nacked}

  defp drain_messages(conn, state, lease, acked, nacked, timeout_ms) do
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
          {:ok, _} ->
            drain_messages(
              conn,
              state,
              lease,
              acked + 1,
              nacked,
              @default_next_receive_timeout_ms
            )

          {:error, _} ->
            drain_messages(
              conn,
              state,
              lease,
              acked,
              nacked + 1,
              @default_next_receive_timeout_ms
            )
        end

      {:msg, _status_msg} ->
        {acked, nacked}
    after
      timeout_ms ->
        {acked, nacked}
    end
  end

  defp checkout_slot(conn, task_pid, state) do
    pool = Map.get(state.conn_pools, conn, %{next_slot: 0, free: [], in_use: %{}})

    case pool.free do
      [{idx, inbox, sid} | rest] ->
        next_pool = %{
          pool
          | free: rest,
            in_use: Map.put(pool.in_use, sid, {idx, inbox, sid, task_pid})
        }

        {:ok, inbox, sid, put_in_pool(conn, next_pool, sid, task_pid, state)}

      [] ->
        if pool.next_slot < state.max_concurrency do
          idx = pool.next_slot
          prefix = state.inbox_prefix || generate_inbox_prefix()
          inbox = "#{prefix}.slot.#{idx}"

          case safe_sub(conn, inbox) do
            {:ok, sid} ->
              next_pool = %{
                pool
                | next_slot: idx + 1,
                  in_use: Map.put(pool.in_use, sid, {idx, inbox, sid, task_pid})
              }

              state = maybe_monitor_conn(%{state | inbox_prefix: prefix}, conn)

              {:ok, inbox, sid, put_in_pool(conn, next_pool, sid, task_pid, state)}

            {:error, reason} ->
              {:error, reason}

            other ->
              {:error, other}
          end
        else
          {:error, :no_free_slot}
        end
    end
  end

  defp maybe_monitor_conn(state, conn) do
    if is_pid(conn) and not Map.has_key?(state.conn_pools, conn) do
      mon_ref = Process.monitor(conn)
      %{state | conn_monitors: Map.put(state.conn_monitors, mon_ref, conn)}
    else
      state
    end
  end

  defp put_in_pool(conn, pool, sid, task_pid, state) do
    %{
      state
      | conn_pools: Map.put(state.conn_pools, conn, pool),
        inflight_by_sid: Map.put(state.inflight_by_sid, sid, task_pid)
    }
  end

  defp release_slot(conn, sid, task_pid, state) do
    case Map.get(state.conn_pools, conn) do
      %{in_use: %{^sid => {idx, inbox, ^sid, ^task_pid}} = in_use} = pool ->
        next_pool = %{
          pool
          | free: [{idx, inbox, sid} | pool.free],
            in_use: Map.delete(in_use, sid)
        }

        conn_pools = Map.put(state.conn_pools, conn, next_pool)
        inflight_by_sid = remove_inflight_sid(state.inflight_by_sid, sid, task_pid, conn_pools)
        %{state | conn_pools: conn_pools, inflight_by_sid: inflight_by_sid}

      _ ->
        state
    end
  end

  defp release_slots_for_pid(pid, state) when is_pid(pid) do
    Enum.reduce(state.conn_pools, state, fn {conn, pool}, acc ->
      pool.in_use
      |> Enum.filter(fn {_sid, {_idx, _inbox, _slot_sid, owner}} -> owner == pid end)
      |> Enum.reduce(acc, fn {sid, _slot}, inner -> release_slot(conn, sid, pid, inner) end)
    end)
  end

  defp release_slots_for_pid(_pid, state), do: state

  defp drop_conn_from_inflight(inflight_by_sid, dropped_in_use, remaining_pools) do
    Enum.reduce(dropped_in_use, inflight_by_sid, fn {sid, {_idx, _inbox, _sid, task_pid}}, acc ->
      remove_inflight_sid(acc, sid, task_pid, remaining_pools)
    end)
  end

  defp remove_inflight_sid(inflight_by_sid, sid, task_pid, conn_pools) do
    if Map.get(inflight_by_sid, sid) == task_pid do
      case find_inflight_pid(conn_pools, sid) do
        nil -> Map.delete(inflight_by_sid, sid)
        other_pid -> Map.put(inflight_by_sid, sid, other_pid)
      end
    else
      inflight_by_sid
    end
  end

  defp find_inflight_pid(conn_pools, sid) do
    Enum.find_value(conn_pools, fn {_conn, pool} ->
      case Map.get(pool.in_use, sid) do
        {_idx, _inbox, ^sid, pid} -> pid
        nil -> nil
      end
    end)
  end

  defp lookup_inflight_pid(%{gnat: conn}, sid, state) when not is_nil(conn) do
    case Map.get(state.conn_pools, conn) do
      %{in_use: %{^sid => {_idx, _inbox, ^sid, pid}}} -> pid
      _ -> nil
    end
  end

  defp lookup_inflight_pid(_msg, sid, state), do: Map.get(state.inflight_by_sid, sid)

  defp pool_slots(pool) do
    pool.free ++
      Enum.map(pool.in_use, fn {_sid, {idx, inbox, sid, _pid}} -> {idx, inbox, sid} end)
  end

  defp pop_polling(state, ref) do
    {spec, polling} = Map.pop!(state.polling, ref)
    {spec, %{state | polling: polling}}
  end

  defp nak_stray_message(%{reply_to: reply_to} = msg, state)
       when is_binary(reply_to) and reply_to != "" do
    conn = Map.get(msg, :gnat) || Enum.at(Map.keys(state.conn_pools), 0)

    if conn do
      Task.start(fn ->
        try do
          Gnat.pub(conn, reply_to, "-NAK")
        rescue
          _ -> :ok
        catch
          _, _ -> :ok
        end
      end)
    end
  end

  defp nak_stray_message(_msg, _state), do: :ok

  defp safe_sub(conn, subject) do
    Gnat.sub(conn, self(), subject)
  rescue
    error -> {:error, error}
  catch
    :exit, reason -> {:error, reason}
  end

  defp safe_unsub(conn, sid) do
    Gnat.unsub(conn, sid)
  rescue
    _ -> :ok
  catch
    _, _ -> :ok
  end

  defp generate_inbox_prefix do
    "_INBOX.state_v1." <> Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)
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
        %{family: ^family, block: ^block} = preacquired ->
          {:ok, preacquired}

        %{family: ^family, block: 0, family_wide: true} = preacquired ->
          {:ok, preacquired}

        _ ->
          LeaseManager.acquire(family, block, server: lease_manager, holder_id: holder_id)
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
