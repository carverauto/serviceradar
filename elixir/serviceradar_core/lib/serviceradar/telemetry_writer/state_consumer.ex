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
    pull_inboxes: %{},
    inflight: %{},
    subscriptions: %{},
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

  def handle_call({:register_pull, conn, inbox, task_pid}, _from, state) do
    case ensure_wildcard_subscription(conn, state) do
      {:ok, next_state} ->
        {:reply, :ok, %{next_state | inflight: Map.put(next_state.inflight, inbox, task_pid)}}

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  @impl true
  def handle_cast({:unregister_pull, inbox, task_pid}, state) do
    inflight =
      if Map.get(state.inflight, inbox) == task_pid do
        Map.delete(state.inflight, inbox)
      else
        state.inflight
      end

    {:noreply, %{state | inflight: inflight}}
  end

  @impl true
  def terminate(_reason, state) do
    Enum.each(state.subscriptions, fn {conn, sid} ->
      safe_unsub(conn, sid)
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

  def handle_info({:DOWN, ref, :process, _pid, _reason}, state)
      when is_map_key(state.polling, ref) do
    {spec, state} = pop_polling(state, ref)
    Process.send_after(self(), {:ready, spec}, state.retry_ms)
    {:noreply, start_pulls(state)}
  end

  def handle_info({:DOWN, mon_ref, :process, _pid, _reason}, state)
      when is_map_key(state.conn_monitors, mon_ref) do
    {conn, conn_monitors} = Map.pop!(state.conn_monitors, mon_ref)

    {:noreply,
     %{
       state
       | conn_monitors: conn_monitors,
         subscriptions: Map.delete(state.subscriptions, conn)
     }}
  end

  def handle_info({:msg, %{topic: topic} = msg}, state) do
    case Map.get(state.inflight, topic) do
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
    inbox_prefix = state.inbox_prefix || generate_inbox_prefix()
    inbox = "#{inbox_prefix}.#{System.unique_integer([:positive])}"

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
      |> Map.put(:inbox, inbox)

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

    start_pulls(%{
      state
      | inbox_prefix: inbox_prefix,
        polling: Map.put(state.polling, task.ref, spec),
        pull_inboxes: Map.put(state.pull_inboxes, task.ref, inbox)
    })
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

  @doc false
  def pull_request_payload(batch) when is_integer(batch) and batch >= 1 do
    # `no_wait: true` without `expires` requests an immediate non-blocking batch:
    # JetStream delivers whatever is currently queued (or a 404 status) and closes
    # the pull request immediately instead of holding it open past the client timeout.
    Jason.encode!(%{batch: batch, no_wait: true})
  end

  defp fetch_batch(conn, durable, state, preacquired_lease, edge) do
    inbox = state.inbox
    consumer = state.consumer
    request_subject = "$JS.API.CONSUMER.MSG.NEXT.#{@stream}.#{durable}"

    batch =
      cond do
        preacquired_lease -> 1
        edge -> state.edge_batch_size
        true -> state.batch_size
      end

    payload = pull_request_payload(batch)

    case GenServer.call(consumer, {:register_pull, conn, inbox, self()}, 5_000) do
      :ok ->
        try do
          case Gnat.pub(conn, request_subject, payload, reply_to: inbox) do
            :ok ->
              if edge do
                messages = collect_edge(batch, [], @default_first_receive_timeout_ms)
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
          GenServer.cast(consumer, {:unregister_pull, inbox, self()})
        end

      _ ->
        {0, 0}
    end
  end

  defp collect_edge(0, acc, _timeout_ms), do: Enum.reverse(acc)

  defp collect_edge(left, acc, timeout_ms) do
    receive do
      {:msg, %{reply_to: reply, body: _} = msg} when is_binary(reply) and reply != "" ->
        collect_edge(left - 1, [msg | acc], @default_next_receive_timeout_ms)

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

  defp ensure_wildcard_subscription(conn, state) when is_map_key(state.subscriptions, conn) do
    {:ok, state}
  end

  defp ensure_wildcard_subscription(conn, state) do
    prefix = state.inbox_prefix || generate_inbox_prefix()
    wildcard = "#{prefix}.*"

    case safe_sub(conn, wildcard) do
      {:ok, sid} ->
        mon_ref = if is_pid(conn), do: Process.monitor(conn)

        conn_monitors =
          if mon_ref, do: Map.put(state.conn_monitors, mon_ref, conn), else: state.conn_monitors

        {:ok,
         %{
           state
           | inbox_prefix: prefix,
             subscriptions: Map.put(state.subscriptions, conn, sid),
             conn_monitors: conn_monitors
         }}

      {:error, reason} ->
        {:error, reason}

      other ->
        {:error, other}
    end
  end

  defp pop_polling(state, ref) do
    {spec, polling} = Map.pop!(state.polling, ref)
    {inbox, pull_inboxes} = Map.pop(state.pull_inboxes, ref)
    inflight = if inbox, do: Map.delete(state.inflight, inbox), else: state.inflight

    {spec, %{state | polling: polling, pull_inboxes: pull_inboxes, inflight: inflight}}
  end

  defp nak_stray_message(%{reply_to: reply_to} = msg, state)
       when is_binary(reply_to) and reply_to != "" do
    conn = Map.get(msg, :gnat) || Enum.at(Map.keys(state.subscriptions), 0)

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
