defmodule ServiceRadar.EventWriter.SessionGrantExpiryReconnectTest do
  @moduledoc """
  The broker expires every NATS session grant about twice a day and closes the connection.
  EventWriter processes that own a `ConsumerSetup.open/1` connection reconnect from that at
  once, without counting a failure or warning; a connection that exits for any other reason
  still backs off as a failure.
  """
  # Primary logger filters are node-global, so this cannot run async.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias ServiceRadar.EventWriter.Config
  alias ServiceRadar.EventWriter.ConsumerReconciler
  alias ServiceRadar.EventWriter.HorizonTopologyConsumer
  alias ServiceRadar.EventWriter.Producer
  alias ServiceRadar.NATS.BrokerErrorLogFilter
  alias ServiceRadar.NATS.SessionGrantExpiry

  @moduletag :db_free

  setup do
    :ok = SessionGrantExpiry.init()

    :ok =
      BrokerErrorLogFilter.install(endpoint: "nats.example.internal:4222", credentials: "none")

    on_exit(fn -> :logger.remove_primary_filter(:serviceradar_nats_broker_errors) end)
  end

  # Each owner's connection-down handler, and the consecutive failure count it keeps.
  @owners [
    {Producer, :setup_failures},
    {ConsumerReconciler, :connect_failures},
    {HorizonTopologyConsumer, :connect_failures}
  ]

  for {owner, failures_key} <- @owners do
    test "#{inspect(owner)} reconnects at once after a grant expiry and backs off after any other exit" do
      owner = unquote(owner)
      failures_key = unquote(failures_key)

      expired = expired_connection()
      {expired_state, expired_log} = down(owner, expired, failures_key)

      assert Map.fetch!(expired_state, failures_key) == 2
      assert_receive :connect, 1_000
      refute expired_log =~ "[warning]"

      closed = spawn(fn -> :ok end)
      {closed_state, closed_log} = down(owner, closed, failures_key)

      assert Map.fetch!(closed_state, failures_key) == 3
      refute_receive :connect, 200
      assert closed_log =~ "[warning]"
    end

    test "#{inspect(owner)} backs off when an expired connection exits for another reason" do
      owner = unquote(owner)
      failures_key = unquote(failures_key)

      expired = expired_connection()
      crash = {:badmatch, {:error, :closed}}
      {crashed_state, crashed_log} = down(owner, expired, failures_key, crash)

      assert Map.fetch!(crashed_state, failures_key) == 3
      refute_receive :connect, 200
      assert crashed_log =~ "[warning]"

      {closed_state, _closed_log} = down(owner, expired, failures_key)
      assert Map.fetch!(closed_state, failures_key) == 3
      refute_receive :connect, 200
    end
  end

  # A connection process that received the broker's expiry -ERR, reported exactly as Gnat
  # reports it, so the real log filter records it.
  defp expired_connection do
    parent = self()

    conn =
      spawn(fn ->
        capture_log(fn ->
          :error_logger.error_report(
            type: :gnat_error_from_broker,
            message: "User Authentication Expired"
          )
        end)

        send(parent, :reported)
      end)

    assert_receive :reported, 1_000
    conn
  end

  defp down(owner, conn, failures_key, reason \\ "connection closed") do
    monitor = make_ref()
    state = owner |> connected_state(conn, monitor) |> Map.put(failures_key, 2)
    parent = self()

    log =
      capture_log(fn ->
        reply = owner.handle_info({:DOWN, monitor, :process, conn, reason}, state)
        send(parent, {:reply, reply})
      end)

    assert_received {:reply, reply}
    {elem(reply, tuple_size(reply) - 1), log}
  end

  defp connected_state(Producer, conn, _monitor) do
    %Producer{
      config: %Config{consumer_name: "synthetic-event-writer", streams: []},
      conn: conn,
      connected: true,
      failed_streams: %{},
      degraded_streams: %{}
    }
  end

  defp connected_state(ConsumerReconciler, conn, monitor) do
    %ConsumerReconciler{
      config: %Config{consumer_name: "synthetic-event-writer", streams: []},
      conn: conn,
      monitor: monitor,
      connected: true
    }
  end

  defp connected_state(HorizonTopologyConsumer, conn, monitor) do
    %HorizonTopologyConsumer{conn: conn, monitor: monitor, connected: true}
  end
end
