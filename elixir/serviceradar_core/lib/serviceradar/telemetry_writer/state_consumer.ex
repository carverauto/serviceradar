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
  @default_retry_ms 5_000
  @default_batch_size 64
  @default_expires_ms 2_000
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
    polling: %{},
    waiting: [],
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
        ack_fun.("+ACK")
        ok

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

    state = %__MODULE__{
      connect_fun: Keyword.get(opts, :connect_fun, &Connection.get/0),
      route_fun: Keyword.get(opts, :route_fun, &Router.route/2),
      lease_manager: Keyword.get(opts, :lease_manager, LeaseManager),
      holder_id: Keyword.get(opts, :holder_id, LeaseManager.default_holder_id()),
      durables: durables,
      batch_size: Keyword.get(opts, :batch_size, @default_batch_size),
      expires_ms: Keyword.get(opts, :expires_ms, @default_expires_ms),
      pull_interval_ms: Keyword.get(opts, :pull_interval_ms, @default_pull_interval_ms),
      retry_ms: Keyword.get(opts, :retry_ms, @default_retry_ms)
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
    case state.connect_fun.() do
      {:ok, conn} ->
        active = MapSet.new(Map.values(state.polling))
        waiting = Enum.reject(state.durables, &MapSet.member?(active, &1.durable_name))
        {:noreply, start_pulls(conn, %{state | waiting: waiting})}

      {:error, _reason} ->
        Process.send_after(self(), :poll, state.retry_ms)
        {:noreply, state}
    end
  catch
    :exit, _reason ->
      Process.send_after(self(), :poll, state.retry_ms)
      {:noreply, state}
  end

  def handle_info({ref, {conn, acked, nacked}}, state) when is_map_key(state.polling, ref) do
    Process.demonitor(ref, [:flush])
    updated = %{state | polling: Map.delete(state.polling, ref),
                        acked: state.acked + acked, nacked: state.nacked + nacked}
    if updated.waiting == [] do
      {:noreply, updated}
    else
      {:noreply, start_pulls(conn, updated)}
    end
  end

  def handle_info(_other, state), do: {:noreply, state}

  defp start_pulls(_conn, %{waiting: []} = state) do
    Process.send_after(self(), :poll, state.pull_interval_ms)
    state
  end

  defp start_pulls(_conn, state) when map_size(state.polling) >= 32, do: state

  defp start_pulls(conn, %{waiting: [spec | rest]} = state) do
    opts = Map.take(state, [:route_fun, :lease_manager, :holder_id, :batch_size, :expires_ms])
    task = Task.async(fn ->
      try do
        {acked, nacked} = poll_durable(conn, spec, opts)
        {conn, acked, nacked}
      rescue
        error ->
          Logger.warning("State pull failed", durable: spec.durable_name, error: inspect(error))
          {conn, 0, 0}
      catch
        :exit, _ -> {conn, 0, 0}
      end
    end)

    start_pulls(conn, %{state | waiting: rest, polling: Map.put(state.polling, task.ref, spec.durable_name)})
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

        {0, 0}
    end
  end

  defp poll_durable(conn, %{durable_name: durable_name} = spec, state) do
    edge = Map.get(spec, :family) == "edge_record_ledger" and state.route_fun == (&Router.route/2)
    fetch_batch(conn, durable_name, state, nil, edge)
  end

  defp fetch_batch(conn, durable, state, preacquired_lease, edge) do
    inbox = "_INBOX.state_v1.#{durable}.#{Ash.UUIDv7.generate()}"
    request_subject = "$JS.API.CONSUMER.MSG.NEXT.#{@stream}.#{durable}"

    payload =
      Jason.encode!(%{
        batch: if(preacquired_lease, do: 1, else: state.batch_size),
        expires: state.expires_ms * 1_000_000,
        no_wait: true
      })

    with {:ok, sid} <- Gnat.sub(conn, self(), inbox) do
      try do
        case Gnat.pub(conn, request_subject, payload, reply_to: inbox) do
          :ok ->
            if edge do
              messages = collect_edge(state.batch_size, [])
              results = Router.route_edge_batch(Enum.map(messages, & &1.body))

              Enum.zip(messages, results)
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
    else
      _ -> {0, 0}
    end
  end

  defp collect_edge(0, acc), do: Enum.reverse(acc)

  defp collect_edge(left, acc) do
    receive do
      {:msg, %{reply_to: reply, body: _} = msg} when is_binary(reply) and reply != "" ->
        collect_edge(left - 1, [msg | acc])

      {:msg, _status} -> Enum.reverse(acc)
    after
      100 -> Enum.reverse(acc)
    end
  end

  defp drain_messages(_conn, _state, lease, acked, nacked)
       when not is_nil(lease) and acked + nacked > 0, do: {acked, nacked}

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

  defp normalize_durable(%{durable_name: _} = spec), do: spec

  defp normalize_durable(name) when is_binary(name) do
    %{durable_name: name, mode: :shared, family: nil, block: nil}
  end

  defp maybe_put_lease(opts, nil), do: opts
  defp maybe_put_lease(opts, lease), do: Keyword.put(opts, :lease, lease)
end
