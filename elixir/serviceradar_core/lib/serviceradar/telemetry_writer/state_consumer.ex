defmodule ServiceRadar.TelemetryWriter.StateConsumer do
  @moduledoc """
  Supervised JetStream pull consumer for `STATE_V1` envelopes.

  Polls the configured shared durable (defaulting to all commuting families via
  `StateStreamSpec`), acquires a fenced block lease via `LeaseManager` for
  block-leased families, invokes `StateOwners.Router.route/2`, and sends `+ACK`
  on `{:ok, _}` or `+NAK` on `{:error, _}`. Gracefully stays idle and retries
  when NATS is unavailable.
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
    :durables,
    :batch_size,
    :expires_ms,
    :pull_interval_ms,
    :retry_ms,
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
  Processes a single pulled JetStream message, routing it through `route_fun`
  and invoking `ack_fun.("+ACK")` on `{:ok, _}` or `ack_fun.("+NAK")` on
  `{:error, _}`.
  """
  @spec handle_delivery(map(), (String.t() -> any()), keyword()) ::
          {:ok, map()} | {:error, term()}
  def handle_delivery(%{body: body} = msg, ack_fun, opts \\ [])
      when is_binary(body) and is_function(ack_fun, 1) do
    route_fun = Keyword.get(opts, :route_fun, &Router.route/2)
    lease_manager = Keyword.get(opts, :lease_manager, LeaseManager)
    route_opts = build_route_opts(body, lease_manager, Keyword.get(opts, :route_opts, []))

    case route_fun.(body, route_opts) do
      {:ok, _} = ok ->
        ack_fun.("+ACK")
        ok

      {:error, reason} = err ->
        Logger.debug("StateConsumer nacking STATE_V1 message",
          topic: Map.get(msg, :topic),
          reason: inspect(reason)
        )

        ack_fun.("+NAK")
        err
    end
  end

  @impl true
  def init(opts) do
    durables =
      Keyword.get_lazy(opts, :durables, fn ->
        Enum.map(StateStreamSpec.shared_families(), fn family ->
          {:ok, spec} = StateStreamSpec.durable_spec(family)
          spec.durable_name
        end)
      end)

    state = %__MODULE__{
      connect_fun: Keyword.get(opts, :connect_fun, &Connection.get/0),
      route_fun: Keyword.get(opts, :route_fun, &Router.route/2),
      lease_manager: Keyword.get(opts, :lease_manager, LeaseManager),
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

  @impl true
  def handle_info(:poll, state) do
    case state.connect_fun.() do
      {:ok, conn} ->
        {acked, nacked} = poll_durables(conn, state)
        Process.send_after(self(), :poll, state.pull_interval_ms)
        {:noreply, %{state | acked: state.acked + acked, nacked: state.nacked + nacked}}

      {:error, _reason} ->
        Process.send_after(self(), :poll, state.retry_ms)
        {:noreply, state}
    end
  catch
    :exit, _reason ->
      Process.send_after(self(), :poll, state.retry_ms)
      {:noreply, state}
  end

  def handle_info(_other, state), do: {:noreply, state}

  defp poll_durables(conn, state) do
    Enum.reduce(state.durables, {0, 0}, fn durable, {a, n} ->
      {da, dn} = fetch_batch(conn, durable, state)
      {a + da, n + dn}
    end)
  end

  defp fetch_batch(conn, durable, state) do
    inbox = "_INBOX.state_v1.#{durable}.#{System.unique_integer([:positive])}"
    request_subject = "$JS.API.CONSUMER.MSG.NEXT.#{@stream}.#{durable}"

    payload =
      Jason.encode!(%{
        batch: state.batch_size,
        expires: state.expires_ms * 1_000_000,
        no_wait: true
      })

    with {:ok, sid} <- Gnat.sub(conn, self(), inbox),
         :ok <- Gnat.pub(conn, request_subject, payload, reply_to: inbox) do
      try do
        drain_messages(conn, state, 0, 0)
      after
        Gnat.unsub(conn, sid)
      end
    else
      _ -> {0, 0}
    end
  end

  defp drain_messages(conn, state, acked, nacked) do
    receive do
      {:msg, %{reply_to: reply_to} = msg} when is_binary(reply_to) and reply_to != "" ->
        ack_fun = fn signal -> Gnat.pub(conn, reply_to, signal) end

        case handle_delivery(msg, ack_fun,
               route_fun: state.route_fun,
               lease_manager: state.lease_manager
             ) do
          {:ok, _} -> drain_messages(conn, state, acked + 1, nacked)
          {:error, _} -> drain_messages(conn, state, acked, nacked + 1)
        end

      {:msg, _status_msg} ->
        {acked, nacked}
    after
      100 ->
        {acked, nacked}
    end
  end

  defp build_route_opts(body, lease_manager, base_opts) do
    case Router.decode_state_input(body) do
      {:ok, %{family: family} = envelope} ->
        if family in Router.block_leased_families() do
          block = Map.get(envelope, :block) || 0

          case LeaseManager.acquire(family, block, server: lease_manager) do
            {:ok, lease} ->
              base_opts
              |> Keyword.put(:lease, lease)
              |> Keyword.put(:lease_lookup_fn, &LeaseManager.lookup/2)

            {:error, _reason} ->
              base_opts
          end
        else
          base_opts
        end

      _ ->
        base_opts
    end
  end
end
