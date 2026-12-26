defmodule ServiceRadar.TelemetryWriter.NatsSubscription do
  @moduledoc """
  Plain-NATS subscription lifecycle shared by the telemetry writer's core-side
  GenServers.

  A process starts with one of:

    * `:subscribe_fun` - `(pid, subject) -> {:ok, sid} | :ok | {:error, term}`
      (tests);
    * `:conn` - an already connected `Gnat` connection;
    * `:connect_fun` - `() -> {:ok, conn} | {:error, term}`, retried every
      `retry_ms/0` until it succeeds and again after the connection exits.

  The owning GenServer forwards `:subscribe` and connection `:DOWN` messages
  to `handle_subscribe/2` and `handle_down/3`.
  """

  require Logger

  @retry_ms 5_000

  @doc "Delay between subscription attempts."
  @spec retry_ms() :: pos_integer()
  def retry_ms, do: @retry_ms

  @doc "Subscribes immediately or schedules the first connect attempt."
  @spec start(map(), String.t()) :: map()
  def start(%{subscribe_fun: fun} = state, subject) when is_function(fun, 2) do
    case fun.(self(), subject) do
      {:ok, sid} -> %{state | sid: sid}
      :ok -> state
      {:error, reason} -> log_failure(subject, reason, state)
    end
  end

  def start(%{conn: conn} = state, subject) when not is_nil(conn) do
    case Gnat.sub(conn, self(), subject) do
      {:ok, sid} -> %{state | sid: sid}
      {:error, reason} -> log_failure(subject, reason, state)
    end
  end

  def start(%{connect_fun: fun} = state, _subject) when is_function(fun, 0) do
    send(self(), :subscribe)
    state
  end

  def start(state, _subject), do: state

  @doc "Handles a scheduled `:subscribe` attempt through `:connect_fun`."
  @spec handle_subscribe(map(), String.t()) :: map()
  def handle_subscribe(%{connect_fun: fun} = state, subject) when is_function(fun, 0) do
    with {:ok, conn} <- fun.(),
         {:ok, sid} <- Gnat.sub(conn, self(), subject) do
      Process.monitor(conn)
      %{state | conn: conn, sid: sid}
    else
      other ->
        Logger.debug("Telemetry writer NATS subscribe pending",
          subject: subject,
          reason: inspect(other)
        )

        Process.send_after(self(), :subscribe, @retry_ms)
        state
    end
  catch
    :exit, reason ->
      Logger.debug("Telemetry writer NATS subscribe pending",
        subject: subject,
        reason: inspect(reason)
      )

      Process.send_after(self(), :subscribe, @retry_ms)
      state
  end

  def handle_subscribe(state, _subject), do: state

  @doc "Resubscribes after the subscribed connection exits."
  @spec handle_down(map(), pid(), String.t()) :: map()
  def handle_down(%{conn: conn, connect_fun: fun} = state, conn, _subject)
      when is_function(fun, 0) do
    Process.send_after(self(), :subscribe, @retry_ms)
    %{state | conn: nil, sid: nil}
  end

  def handle_down(state, _pid, _subject), do: state

  defp log_failure(subject, reason, state) do
    Logger.warning("Telemetry writer NATS subscribe failed",
      subject: subject,
      reason: inspect(reason)
    )

    state
  end
end
