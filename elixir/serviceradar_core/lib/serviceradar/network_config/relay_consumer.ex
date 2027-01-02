defmodule ServiceRadar.NetworkConfig.RelayConsumer do
  @moduledoc """
  Reassembles bounded `record-relay:v1` chunks (`<= 256 KiB` per frame) from
  `serviceradar-ncm-chasm` on `addons.records.ncm.v1` (stream `ADDON_RECORDS`),
  verifies the attested `Sr-Agent-Id` / `Sr-Addon-Instance` origin against an
  enabled, approved `ncm` `AddonAssignment`, and forwards verified payloads to
  `ServiceRadar.NetworkConfig.Orchestrator.handle_relay_result/2`.

  Incomplete chunks are NOT acknowledged until the entire payload is reassembled
  and durably committed by the handler; handler failures send `-NAK` across all
  buffered chunk handles so JetStream redelivers cleanly without data loss.
  """

  use GenServer

  alias ServiceRadar.Edge.AddonRecordsStream
  alias ServiceRadar.NATS.Connection
  alias ServiceRadar.NATS.JetstreamConsumer
  alias ServiceRadar.NetworkConfig.Orchestrator
  alias ServiceRadar.NetworkConfig.RelayReassembler
  alias ServiceRadar.NetworkConfig.TargetResolver

  require Logger

  @durable_name "serviceradar-ncm-records"
  @subject "addons.records.ncm.v1"
  @ack_wait_ns 60_000_000_000
  @max_ack_pending 16_384
  @progress_interval_ms 20_000

  def subject, do: @subject
  def durable_name, do: @durable_name
  def stream_name, do: AddonRecordsStream.stream_name()

  def durable_options do
    [
      stream_name: stream_name(),
      consumer_name: @durable_name,
      filter_subject: @subject,
      description: "NCM Chasm chunked record relay consumer for #{@subject}",
      ensure_stream: false,
      allow_stream_fallback: false,
      ack_policy: :explicit,
      ack_wait: @ack_wait_ns,
      max_deliver: -1,
      max_ack_pending: @max_ack_pending
    ]
  end

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  defdelegate ingest_chunk(buffer, chunk, opts \\ []), to: RelayReassembler

  @doc "Extract and verify attested `sr-agent-id` and `sr-addon-instance` headers."
  @spec verify_origin(list() | map() | nil, keyword()) ::
          {:ok, %{agent_id: String.t(), addon_instance: String.t()}} | {:error, term()}
  def verify_origin(headers, opts \\ []) do
    verifier =
      Keyword.get(opts, :assignment_verifier, &TargetResolver.verify_attested_assignment/2)

    with agent_id when is_binary(agent_id) and agent_id != "" <- header(headers, "sr-agent-id"),
         instance when is_binary(instance) and instance != "" <-
           header(headers, "sr-addon-instance"),
         :ok <- verifier.(agent_id, instance) do
      {:ok, %{agent_id: agent_id, addon_instance: instance}}
    else
      {:error, reason} -> {:error, reason}
      _ -> {:error, :missing_attested_origin}
    end
  end

  @impl true
  def init(opts) do
    handler = Keyword.get(opts, :handler, &Orchestrator.handle_relay_result/1)

    assignment_verifier =
      Keyword.get(opts, :assignment_verifier, &TargetResolver.verify_attested_assignment/2)

    state = %{
      chunks: %{},
      handler: handler,
      assignment_verifier: assignment_verifier,
      conn: nil,
      conn_ref: nil,
      conn_gen: 0,
      inbox: nil,
      poll_timer: nil,
      progress_timer: nil,
      reconnect_timer: nil
    }

    if Keyword.get(opts, :connect_on_boot, true) do
      {:ok, state, {:continue, :connect}}
    else
      {:ok, state}
    end
  end

  @impl true
  def handle_continue(:connect, state) do
    state = cancel_timers(state)
    gen = state.conn_gen + 1
    _ = Task.start(fn -> ServiceRadar.NetworkConfig.Search.ensure_bm25_indexes() end)
    inbox = "_INBOX.ncm_records." <> Ecto.UUID.generate()

    with {:ok, conn} <- Connection.get(),
         {:ok, _} <- JetstreamConsumer.ensure_durable(conn, durable_options()),
         {:ok, _} <- Gnat.sub(conn, self(), inbox) do
      conn_ref = Process.monitor(conn)
      poll_timer = Process.send_after(self(), {:poll, gen}, 0)
      progress_timer = Process.send_after(self(), {:progress, gen}, @progress_interval_ms)

      {:noreply,
       %{
         state
         | conn: conn,
           conn_ref: conn_ref,
           conn_gen: gen,
           inbox: inbox,
           poll_timer: poll_timer,
           progress_timer: progress_timer,
           reconnect_timer: nil
       }}
    else
      _ ->
        reconnect_timer = Process.send_after(self(), :reconnect, 5_000)

        {:noreply,
         %{
           state
           | conn: nil,
             conn_ref: nil,
             conn_gen: gen,
             inbox: nil,
             poll_timer: nil,
             progress_timer: nil,
             reconnect_timer: reconnect_timer
         }}
    end
  end

  @impl true
  def handle_info(:reconnect, %{conn: nil} = state) do
    {:noreply, %{state | reconnect_timer: nil}, {:continue, :connect}}
  end

  def handle_info(:reconnect, state), do: {:noreply, %{state | reconnect_timer: nil}}

  def handle_info({:poll, gen}, %{conn: conn, inbox: inbox, conn_gen: gen} = state)
      when not is_nil(conn) do
    {chunks, stale_handles} = RelayReassembler.evict_stale(state.chunks)
    if stale_handles != [], do: ack_all(conn, stale_handles, "-NAK")

    {chunks, room_handles} =
      if RelayReassembler.buffered_frame_count(chunks) >= RelayReassembler.max_buffered_frames() do
        RelayReassembler.evict_for_poll_room(chunks, 64)
      else
        {chunks, []}
      end

    if room_handles != [], do: ack_all(conn, room_handles, "-NAK")

    buffered = RelayReassembler.buffered_frame_count(chunks)
    room = max(RelayReassembler.max_buffered_frames() - buffered, 0)

    if room > 0 do
      payload = Jason.encode!(%{batch: min(room, 64), no_wait: true})

      _ =
        Gnat.pub(conn, "$JS.API.CONSUMER.MSG.NEXT.#{stream_name()}.#{@durable_name}", payload,
          reply_to: inbox
        )
    end

    poll_timer = Process.send_after(self(), {:poll, gen}, 1_000)
    {:noreply, %{state | chunks: chunks, poll_timer: poll_timer}}
  end

  def handle_info({:poll, _stale_gen}, state), do: {:noreply, state}

  def handle_info({:progress, gen}, %{conn: conn, conn_gen: gen} = state) when not is_nil(conn) do
    {chunks, stale_handles} = RelayReassembler.evict_stale(state.chunks)
    if stale_handles != [], do: ack_all(conn, stale_handles, "-NAK")

    chunks
    |> Map.values()
    |> Enum.flat_map(fn entry ->
      Map.values(entry.handles) ++ Map.get(entry, :dup_handles, [])
    end)
    |> then(&ack_all(conn, &1, "+WPI"))

    progress_timer = Process.send_after(self(), {:progress, gen}, @progress_interval_ms)
    {:noreply, %{state | chunks: chunks, progress_timer: progress_timer}}
  end

  def handle_info({:progress, _stale_gen}, state), do: {:noreply, state}

  # NATS JetStream responds to idle `no_wait: true` pull requests on `inbox` with
  # empty-body status control frames (e.g. `404 No Messages`, `408 Request Timeout`,
  # `100 Idle Heartbeat`) carrying no `$JS.ACK.*` reply_to. Ignore them silently.
  def handle_info({:msg, %{body: "", reply_to: reply_to}}, state)
      when not is_binary(reply_to) or reply_to == "" do
    {:noreply, state}
  end

  def handle_info({:msg, %{body: ""} = msg}, state) when not is_map_key(msg, :reply_to) do
    {:noreply, state}
  end

  def handle_info({:msg, %{body: body, reply_to: reply_to} = msg}, state) do
    headers = Map.get(msg, :headers) || []

    next_state =
      with {:ok, origin} <- verify_origin(headers, assignment_verifier: state.assignment_verifier),
           {:ok, decoded} when is_map(decoded) <- Jason.decode(body),
           :ok <- RelayReassembler.validate_chunk(decoded) do
        {chunks, evicted_handles} =
          RelayReassembler.maybe_evict_for_budget(state.chunks, decoded, origin)

        if evicted_handles != [], do: ack_all(state.conn, evicted_handles, "-NAK")

        case RelayReassembler.ingest_chunk(chunks, decoded, origin: origin, ack_handle: reply_to) do
          {:pending, buf} ->
            {buf, released} = RelayReassembler.drain_released_handles(buf)
            if released != [], do: ack_all(state.conn, released, "+ACK")
            %{state | chunks: buf}

          {:ok, result, buf, handles} ->
            handle_completed_relay(state.conn, state.handler, result, handles)
            %{state | chunks: buf}

          {:error, reason, buf, handles} ->
            Logger.warning("NCM relay chunk rejected: #{inspect(reason)}")
            ack_all(state.conn, handles, "+ACK")
            %{state | chunks: buf}
        end
      else
        {:error, %Ash.Error.Unknown{} = reason} ->
          Logger.warning("NCM relay origin check transiently unavailable",
            reason: inspect(reason)
          )

          ack_all(state.conn, [reply_to], "-NAK")
          state

        {:error, reason} ->
          Logger.warning("NCM relay message rejected: #{inspect(reason)}")
          ack_all(state.conn, [reply_to], "+ACK")
          state

        _ ->
          ack_all(state.conn, [reply_to], "+ACK")
          state
      end

    {:noreply, next_state}
  end

  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{conn_ref: ref} = state) do
    state = cancel_timers(state)
    reconnect_timer = Process.send_after(self(), :reconnect, 5_000)

    {:noreply,
     %{
       state
       | conn: nil,
         conn_ref: nil,
         conn_gen: state.conn_gen + 1,
         inbox: nil,
         poll_timer: nil,
         progress_timer: nil,
         reconnect_timer: reconnect_timer
     }}
  end

  def handle_info({:DOWN, _ref, :process, _pid, _reason}, state), do: {:noreply, state}

  defp cancel_timers(state) do
    cancel_timer(state.poll_timer)
    cancel_timer(state.progress_timer)
    cancel_timer(state.reconnect_timer)
    %{state | poll_timer: nil, progress_timer: nil, reconnect_timer: nil}
  end

  defp cancel_timer(ref) when is_reference(ref) do
    Process.cancel_timer(ref)
    :ok
  end

  defp cancel_timer(_), do: :ok

  defp handle_completed_relay(conn, handler, result, handles) do
    case safe_handle(handler, result) do
      :ok ->
        ack_all(conn, handles, "+ACK")

      {:error, :rejected} ->
        Logger.warning("NCM relay result permanently rejected")
        ack_all(conn, handles, "+ACK")

      {:error, reason} ->
        Logger.warning("NCM relay handler failed; nacking chunks for redelivery",
          reason: inspect(reason)
        )

        ack_all(conn, handles, "-NAK")
    end
  end

  defp safe_handle(handler, result) do
    handler.(result)
  rescue
    error -> {:error, error}
  catch
    :exit, reason -> {:error, reason}
  end

  defp header(headers, name) when is_map(headers) or is_list(headers) do
    Enum.find_value(headers, fn {k, v} ->
      if is_binary(k) and String.downcase(k, :ascii) == name do
        val = List.first(List.wrap(v))
        if is_binary(val), do: String.trim(val)
      end
    end)
  end

  defp header(_, _), do: nil

  defp ack_all(nil, _handles, _signal), do: :ok

  defp ack_all(conn, handles, signal) do
    Enum.each(handles, fn
      reply_to when is_binary(reply_to) and reply_to != "" ->
        _ = Gnat.pub(conn, reply_to, signal)

      _ ->
        :ok
    end)
  end
end
