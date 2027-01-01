defmodule ServiceRadar.EventWriter.RoutingTelemetryConsumer do
  @moduledoc """
  Coordinator-owned NATS JetStream pull consumer for the `ROUTING_TELEMETRY`
  stream (`routing.telemetry.>`).

  Pulls BGP prefix/update counter samples, IGP adjacency transitions, and BFD
  session-state flap transitions from JetStream and dispatches them to
  `ServiceRadar.EventWriter.Processors.RoutingTelemetry.process_batch/1` so
  every routing metric and OCSF event flows strictly through JetStream to the
  active telemetry backend.
  """

  use GenServer

  alias Gnat.Jetstream.API.Consumer, as: JetstreamConsumerApi
  alias Gnat.Jetstream.API.Util
  alias ServiceRadar.EventWriter.Config
  alias ServiceRadar.EventWriter.Config.Streams
  alias ServiceRadar.EventWriter.ConsumerSetup
  alias ServiceRadar.EventWriter.Processors.RoutingTelemetry

  require Logger

  @durable_name "serviceradar-event-writer-routing-telemetry"
  @pull_batch_size 64
  @pull_expires_ns 2_000_000_000
  @idle_poll_ms 1_000
  @max_deliver 5

  defstruct [
    :nats,
    :conn,
    :monitor,
    :pull_subject,
    :sub_sid,
    :timer_ref,
    :pull_id,
    connected: false,
    connect_failures: 0,
    pull_inflight: 0
  ]

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  @spec stream_name() :: String.t()
  def stream_name, do: stream_config().stream_name

  @spec durable_name() :: String.t()
  def durable_name, do: @durable_name

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    config = Config.load()

    state = %__MODULE__{
      nats: Keyword.get(opts, :nats, config.nats)
    }

    send(self(), :connect)
    {:ok, state}
  end

  @impl true
  def handle_info(:connect, state) do
    state = cancel_timer(state)

    case ConsumerSetup.open(state.nats) do
      {:ok, conn, monitor} ->
        case ensure_stream_and_consumer(conn) do
          :ok ->
            pull_subject = "_INBOX.routing_telemetry.#{:erlang.unique_integer([:positive])}"
            {:ok, sid} = Gnat.sub(conn, self(), pull_subject)

            Logger.info("RoutingTelemetryConsumer connected to JetStream stream #{stream_name()}")

            next = %{
              state
              | conn: conn,
                monitor: monitor,
                pull_subject: pull_subject,
                sub_sid: sid,
                connected: true,
                connect_failures: 0,
                pull_inflight: 0,
                pull_id: nil
            }

            send(self(), :pull)
            {:noreply, next}

          {:error, reason} ->
            cleanup_connection(conn, monitor)
            {:noreply, schedule_reconnect(state, reason)}
        end

      {:error, reason} ->
        {:noreply, schedule_reconnect(state, reason)}
    end
  end

  def handle_info(:pull, %{connected: true, pull_inflight: 0} = state) do
    state = cancel_timer(state)
    request = Jason.encode!(%{batch: @pull_batch_size, expires: @pull_expires_ns})
    subject = "$JS.API.CONSUMER.MSG.NEXT.#{stream_name()}.#{@durable_name}"

    case Gnat.pub(state.conn, subject, request, reply_to: state.pull_subject) do
      :ok ->
        pull_id = make_ref()

        timer_ref =
          Process.send_after(
            self(),
            {:pull_timeout, pull_id},
            div(@pull_expires_ns, 1_000_000) + 500
          )

        {:noreply,
         %{state | pull_inflight: @pull_batch_size, pull_id: pull_id, timer_ref: timer_ref}}

      {:error, reason} ->
        cleanup_connection(state.conn, state.monitor)
        {:noreply, schedule_reconnect(%{state | connected: false}, reason)}
    end
  end

  def handle_info(:pull, state), do: {:noreply, state}

  def handle_info({:pull_timeout, pull_id}, %{connected: true, pull_id: pull_id} = state) do
    timer_ref = Process.send_after(self(), :pull, @idle_poll_ms)
    {:noreply, %{state | pull_inflight: 0, pull_id: nil, timer_ref: timer_ref}}
  end

  def handle_info({:pull_timeout, _stale_pull_id}, state), do: {:noreply, state}

  def handle_info({:msg, %{body: body, reply_to: reply_to}}, %{connected: true} = state) do
    if is_binary(body) and byte_size(body) > 0 do
      case RoutingTelemetry.process_batch([%{data: body}]) do
        {:ok, _} ->
          ack(state.conn, reply_to, "+ACK")

        {:error, reason} ->
          Logger.warning("RoutingTelemetryConsumer batch failed", reason: inspect(reason))
          ack(state.conn, reply_to, "-NAK")
      end
    end

    remaining = max(state.pull_inflight - 1, 0)

    next =
      if remaining == 0 do
        cleared = cancel_timer(%{state | pull_inflight: 0, pull_id: nil})
        send(self(), :pull)
        cleared
      else
        %{state | pull_inflight: remaining}
      end

    {:noreply, next}
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, %{monitor: ref} = state) do
    state = cancel_timer(state)
    {:noreply, schedule_reconnect(%{state | connected: false, conn: nil, monitor: nil}, reason)}
  end

  def handle_info(_other, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    _ = cancel_timer(state)
    cleanup_connection(state.conn, state.monitor)
    :ok
  end

  defp stream_config, do: Streams.routing_telemetry_stream()

  defp ensure_stream_and_consumer(conn) do
    cfg = stream_config()

    stream_payload = %{
      name: cfg.stream_name,
      subjects: [cfg.subject],
      retention: cfg.stream_retention,
      storage: cfg.stream_storage,
      discard: cfg.stream_discard,
      max_bytes: cfg.stream_max_bytes,
      max_age: cfg.stream_max_age
    }

    with :ok <- ensure_stream(conn, cfg.stream_name, stream_payload) do
      ensure_consumer(conn, cfg)
    end
  end

  defp ensure_stream(conn, name, payload) do
    case Util.request(conn, "$JS.API.STREAM.INFO.#{name}", "") do
      {:ok, _} ->
        :ok

      _ ->
        case Util.request(conn, "$JS.API.STREAM.CREATE.#{name}", Jason.encode!(payload)) do
          {:ok, _} -> :ok
          {:error, reason} -> {:error, reason}
        end
    end
  end

  defp ensure_consumer(conn, cfg) do
    case JetstreamConsumerApi.info(conn, cfg.stream_name, @durable_name) do
      {:ok, _} ->
        :ok

      _ ->
        consumer = %JetstreamConsumerApi{
          stream_name: cfg.stream_name,
          durable_name: @durable_name,
          filter_subject: cfg.subject,
          ack_policy: :explicit,
          deliver_policy: :all,
          max_deliver: @max_deliver
        }

        case JetstreamConsumerApi.create(conn, consumer) do
          {:ok, _} -> :ok
          {:error, reason} -> {:error, reason}
        end
    end
  end

  defp ack(conn, reply_to, signal) when is_pid(conn) and is_binary(reply_to) do
    Gnat.pub(conn, reply_to, signal)
  catch
    :exit, _ -> :ok
  end

  defp ack(_conn, _reply_to, _signal), do: :ok

  defp schedule_reconnect(state, reason) do
    state = cancel_timer(state)
    failures = state.connect_failures + 1
    delay = min(1_000 * failures, 30_000)

    Logger.warning(
      "RoutingTelemetryConsumer connection failed: #{inspect(reason)}, retrying in #{delay}ms"
    )

    timer_ref = Process.send_after(self(), :connect, delay)

    %{
      state
      | connected: false,
        connect_failures: failures,
        pull_inflight: 0,
        pull_id: nil,
        timer_ref: timer_ref
    }
  end

  defp cancel_timer(%{timer_ref: ref} = state) when is_reference(ref) do
    Process.cancel_timer(ref, async: true, info: false)
    %{state | timer_ref: nil}
  end

  defp cancel_timer(state), do: %{state | timer_ref: nil}

  defp cleanup_connection(nil, _monitor), do: :ok

  defp cleanup_connection(conn, monitor) do
    if is_reference(monitor), do: Process.demonitor(monitor, [:flush])
    if is_pid(conn) and Process.alive?(conn), do: Gnat.stop(conn)
    :ok
  rescue
    _ -> :ok
  end
end
