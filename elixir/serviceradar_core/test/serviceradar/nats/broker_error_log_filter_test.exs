defmodule ServiceRadar.NATS.BrokerErrorLogFilterTest do
  # Primary logger filters are node-global, so this cannot run async.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias ServiceRadar.NATS.BrokerErrorLogFilter
  alias ServiceRadar.NATS.SessionGrantExpiry

  defmodule FakeBroker do
    @moduledoc false
    # Accepts NATS clients on loopback, greets each with INFO and hands the socket to the
    # test, which plays the broker's side of a close.

    @info ~s(INFO {"server_id":"synthetic","version":"2.10.0","headers":true,"max_payload":1048576}\r\n)

    def start(test_pid) do
      {:ok, listen} =
        :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])

      {:ok, port} = :inet.port(listen)
      spawn_link(fn -> accept_loop(listen, test_pid) end)
      port
    end

    defp accept_loop(listen, test_pid) do
      case :gen_tcp.accept(listen) do
        {:ok, socket} ->
          :ok = :gen_tcp.send(socket, @info)
          :ok = :gen_tcp.controlling_process(socket, test_pid)
          send(test_pid, {:accepted, socket})
          accept_loop(listen, test_pid)

        {:error, _closed} ->
          :ok
      end
    end
  end

  setup do
    :ok = SessionGrantExpiry.init()

    :ok =
      BrokerErrorLogFilter.install(
        endpoint: "nats.example.internal:4222",
        credentials: "tls_cert=/etc/serviceradar/certs/web.pem"
      )

    on_exit(fn -> :logger.remove_primary_filter(:serviceradar_nats_broker_errors) end)
  end

  test "logs the full broker error with the connection identity" do
    Process.register(self(), :synthetic_web_nats)

    # A broker message longer than the inspect limit exporters apply, so a
    # truncating renderer would cut the subject off.
    subject = "logs.internal.audit." <> String.duplicate("x", 120)
    message = ~s(Permissions Violation for Publish to "#{subject}")

    # Exactly how Gnat reports a broker -ERR (Gnat.process_message/2).
    log =
      capture_log(fn ->
        :error_logger.error_report(type: :gnat_error_from_broker, message: message)
      end)

    assert log =~
             "NATS broker error on connection synthetic_web_nats " <>
               "(nats.example.internal:4222, credentials: tls_cert=/etc/serviceradar/certs/web.pem): " <>
               message
  end

  test "downgrades planned User Authentication Expired session grant expiry to info" do
    Process.register(self(), :synthetic_web_nats)

    error_log =
      capture_log([level: :error], fn ->
        :error_logger.error_report(
          type: :gnat_error_from_broker,
          message: "User Authentication Expired"
        )
      end)

    refute error_log =~ "User Authentication Expired"
    refute error_log =~ "NATS session grant expired"

    info_log =
      capture_log([level: :info], fn ->
        :error_logger.error_report(
          type: :gnat_error_from_broker,
          message: "User Authentication Expired"
        )
      end)

    assert info_log =~
             "NATS session grant expired on connection synthetic_web_nats " <>
               "(nats.example.internal:4222, credentials: tls_cert=/etc/serviceradar/certs/web.pem); " <>
               "reconnecting to re-authenticate"
  end

  # The real close path: a supervised Gnat connection the broker expires and closes, beside one
  # the broker closes for no stated reason, each reconnected by Gnat.ConnectionSupervisor.
  test "an expired grant's close is one info line naming its connection; another close is still an error" do
    port = FakeBroker.start(self())

    log =
      capture_log(fn ->
        expiring = connect(:synthetic_publisher_bulk, port)
        closing = connect(:synthetic_publisher_interactive, port)

        :ok = :gen_tcp.send(expiring, "-ERR 'User Authentication Expired'\r\n")
        :ok = :gen_tcp.close(expiring)
        :ok = :gen_tcp.close(closing)

        # Each supervisor logs the exit before it reconnects.
        assert_receive {:accepted, _}, 5_000
        assert_receive {:accepted, _}, 5_000
      end)

    assert [line] =
             log
             |> String.split("\n")
             |> Enum.filter(&(&1 =~ "NATS session grant expired"))

    assert line =~ "[info] NATS session grant expired on connection synthetic_publisher_bulk "
    refute log =~ ":synthetic_publisher_bulk terminating"

    # Exactly one supervisor reports a failed connection: the one whose grant did not expire.
    assert log =~ "GenServer :synthetic_publisher_interactive terminating"
    assert [_] = Regex.scan(~r/connection failed "connection closed"/, log)
  end

  test "leaves other error reports untouched" do
    log =
      capture_log(fn ->
        :error_logger.error_report(type: :some_other_report, message: "unrelated")
      end)

    assert log =~ "some_other_report"
    refute log =~ "NATS broker error"
  end

  defp connect(name, port) do
    settings = %{host: ~c"127.0.0.1", port: port}

    start_supervised!(
      Supervisor.child_spec(
        {Gnat.ConnectionSupervisor,
         %{name: name, backoff_period: 50, connection_settings: [settings]}},
        id: name
      )
    )

    assert_receive {:accepted, socket}, 5_000
    socket
  end
end
