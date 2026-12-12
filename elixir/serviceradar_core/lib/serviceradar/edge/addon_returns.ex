defmodule ServiceRadar.Edge.AddonReturns do
  @moduledoc """
  Coordinator-owned pull consumer. Only the head of each instance queue can
  run. JetStream retains all unconfirmed bytes, including during disconnects.

  `ADDON_RETURNS` is a work queue that refuses new messages once full: a settled
  return frees its space, and a waiting one is never evicted to make room, so
  the publisher learns that the stream is full. Unconfirmed returns are held in
  memory, which the stream's byte limit therefore bounds.

  The durable is recreated on every connection. The work queue still holds every
  unconfirmed return, so a new durable hands them out in stream order; an old one
  would deliver newer returns before those its last owner left unconfirmed.
  """

  use GenServer

  alias Gnat.Jetstream.API.Consumer
  alias ServiceRadar.Edge.AddonReturn
  alias ServiceRadar.EventWriter.JetStreamAck
  alias ServiceRadar.NATS.Connection
  alias ServiceRadar.NATS.JetstreamConsumer

  @stream "ADDON_RETURNS"
  @durable "addon-returns-v1"
  @day 86_400_000_000_000
  # Wide enough that returns waiting for offline agents leave room for every
  # other instance.
  @bound 20_000
  @batch 256

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(opts) do
    send(self(), :connect)

    {:ok,
     %{
       publish: Keyword.get(opts, :publish, &Gnat.pub/3),
       deliver: Keyword.get(opts, :deliver, &AddonReturn.deliver/2),
       conn: nil,
       inbox: nil,
       queues: %{},
       busy: %{},
       pending: %{}
     }}
  end

  @doc false
  def options do
    config = Application.get_env(:serviceradar_core, __MODULE__, [])

    [
      stream_name: @stream,
      consumer_name: @durable,
      filter_subject: "addons.returns.*.v1",
      allow_stream_fallback: false,
      stream_max_age: @day,
      stream_storage: "file",
      stream_retention: "workqueue",
      stream_discard: "new",
      stream_max_bytes: Keyword.get(config, :max_bytes, 67_108_864),
      stream_replicas: Keyword.get(config, :replicas, 3),
      max_ack_pending: @bound,
      max_deliver: -1,
      ack_wait: 30_000_000_000,
      ack_policy: :explicit
    ]
  end

  @impl true
  def handle_info(:connect, state) do
    inbox = "_INBOX.addon_returns." <> Ecto.UUID.generate()

    with {:ok, conn} <- Connection.get(),
         {:ok, _} <- JetstreamConsumer.delete_durable(conn, @stream, @durable),
         {:ok, _} <- JetstreamConsumer.ensure_durable(conn, options()),
         {:ok, _} <- Gnat.sub(conn, self(), inbox) do
      Process.monitor(conn)
      send(self(), :poll)
      send(self(), :progress)
      {:noreply, %{state | conn: conn, inbox: inbox}}
    else
      _ ->
        Process.send_after(self(), :connect, 5_000)
        {:noreply, state}
    end
  end

  def handle_info(:poll, state) do
    room = @bound - map_size(state.pending)

    if room > 0 do
      Consumer.request_next_message(state.conn, @stream, @durable, state.inbox, nil,
        batch: min(room, @batch),
        expires: 900_000_000
      )
    end

    Process.send_after(self(), :poll, 1_000)
    {:noreply, state}
  end

  def handle_info(:progress, state) do
    Enum.each(state.pending, fn {_, reply} -> state.publish.(state.conn, reply, "+WPI") end)
    Process.send_after(self(), :progress, 10_000)
    {:noreply, state}
  end

  def handle_info({:msg, %{reply_to: reply} = msg}, state) do
    case JetStreamAck.parse(reply) do
      %{stream: @stream, consumer: @durable, stream_sequence: seq, timestamp: sent} ->
        {:noreply, enqueue(state, seq, sent, reply, msg)}

      _ ->
        {:noreply, state}
    end
  end

  def handle_info({:retry, key}, state), do: {:noreply, dispatch(state, key)}

  def handle_info({ref, result}, state) when is_reference(ref) do
    Process.demonitor(ref, [:flush])
    {key, busy} = Map.pop!(state.busy, ref)
    {:noreply, settle(%{state | busy: busy}, key, result)}
  end

  def handle_info({:DOWN, _, :process, conn, _}, %{conn: conn} = state),
    do: {:stop, :disconnected, state}

  def handle_info(_, state), do: {:noreply, state}

  defp enqueue(state, seq, sent, reply, msg) do
    case AddonReturn.decode(msg) do
      :invalid ->
        reject(state, reply)
        state

      _ when is_map_key(state.pending, seq) ->
        put_in(state.pending[seq], reply)

      {:ok, key, frame} ->
        queue = Map.get(state.queues, key, :queue.new())
        item = {seq, sent, frame}

        updated =
          state
          |> put_in([:pending, seq], reply)
          |> put_in([:queues, key], :queue.in(item, queue))

        if :queue.is_empty(queue), do: dispatch(updated, key), else: updated
    end
  end

  defp dispatch(state, key) do
    {:value, {_, sent, frame}} = :queue.peek(state.queues[key])
    deliver = state.deliver

    task =
      Task.async(fn ->
        try do
          if System.system_time(:nanosecond) - sent >= @day,
            do: :reject,
            else: deliver.(key, frame)
        rescue
          _ -> :retry
        catch
          :exit, _ -> :retry
        end
      end)

    put_in(state.busy[task.ref], key)
  end

  defp settle(state, key, :retry) do
    Process.send_after(self(), {:retry, key}, 5_000)
    state
  end

  defp settle(state, key, result) do
    {{:value, {seq, _, _}}, rest} = :queue.out(state.queues[key])
    {reply, pending} = Map.pop!(state.pending, seq)

    case result do
      :ack -> state.publish.(state.conn, reply, "+ACK")
      :reject -> reject(state, reply)
    end

    state = %{state | pending: pending}

    if :queue.is_empty(rest) do
      %{state | queues: Map.delete(state.queues, key)}
    else
      dispatch(put_in(state.queues[key], rest), key)
    end
  end

  defp reject(state, reply) do
    :telemetry.execute([:serviceradar, :addon_returns, :rejected], %{count: 1}, %{})
    state.publish.(state.conn, reply, "+TERM")
  end
end
