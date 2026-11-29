defmodule ServiceRadar.NATS.SessionGrantExpiry do
  @moduledoc """
  The NATS connections on this node whose session grant the broker just expired, so that the
  close which follows is reported as the planned reconnect it is.

  `ServiceRadar.NATS.ManagedCertificateAuthorization` grants every connection a user JWT that
  expires after about 12 hours (jittered). At expiry the broker sends
  `-ERR 'User Authentication Expired'` and closes the socket, Gnat stops with
  `"connection closed"`, and whatever owns the connection reconnects with a fresh grant.
  Nothing is lost, but without this record every layer reports that stop as a failure: the
  connection's own terminate report, `Gnat.ConnectionSupervisor`'s "connection failed", and the
  `:DOWN` handler of a process that monitors its connection itself.

  `ServiceRadar.NATS.BrokerErrorLogFilter` calls `mark/0` when it sees the expiry `-ERR`. The
  filter runs in the Gnat connection process, so the record is keyed by that pid and names the
  process that started the connection (the head of its `$ancestors`). Then:

    * the filter drops the connection's crash reports for a `"connection closed"` stop
      (`planned_stop?/2`);
    * the filter drops `Gnat.ConnectionSupervisor`'s "connection failed" line in the supervisor
      that started the connection (`take_owned_by/2`);
    * an owner that monitors its connection treats the `:DOWN` as planned (`take/2`), as the
      EventWriter processes holding a `ServiceRadar.EventWriter.ConsumerSetup.open/1`
      connection do.

  Only a stop whose reason is exactly `"connection closed"` is the planned close. Any other
  exit of a marked connection is a failure, and the record is discarded so it cannot excuse a
  later close. A close with no expiry `-ERR` before it is not recorded and is still reported as
  a failure. A record counts for 60 seconds only: the broker closes the socket right after the
  `-ERR`, so a connection that survives longer and dies later dies of something else. Records
  are deleted when taken, and every `mark/0` prunes expired ones, so the table holds at most the
  expiries of one window.

  The table is created by `init/0` from `ServiceRadar.NATS.Supervisor`, beside
  `ServiceRadar.NATS.PublishDenials`. Without it nothing is recorded and every close is reported
  as a failure.
  """

  @table __MODULE__
  @window_ms 60_000
  @closed "connection closed"

  @doc """
  Creates the node's table if it does not exist. The caller owns it, so it is called from a
  long-lived process: the NATS supervisor that installs the log filter.
  """
  @spec init() :: :ok
  def init do
    if :ets.whereis(@table) == :undefined do
      :ets.new(@table, [:named_table, :public, :set, read_concurrency: true])
    end

    :ok
  rescue
    # Another process created it between the check and the call.
    ArgumentError -> :ok
  end

  @doc """
  Records, from inside a connection process, that the broker expired its session grant.
  Never raises: it runs inside a logger filter, and a filter that raises is removed.
  """
  @spec mark() :: :ok
  def mark do
    now = now_ms()
    :ets.insert(@table, {self(), owner(), now})
    :ets.select_delete(@table, [{{:_, :_, :"$1"}, [{:<, :"$1", now - @window_ms}], [true]}])
    :ok
  rescue
    ArgumentError -> :ok
  end

  @doc """
  Whether `conn` stopping with `reason` is the planned close after its session grant expired
  within the window. Does not consume the record of a planned close; discards it for any other
  reason.
  """
  @spec planned_stop?(pid(), term()) :: boolean()
  def planned_stop?(conn, @closed) do
    case :ets.lookup(@table, conn) do
      [{^conn, _owner, at}] -> fresh?(at)
      [] -> false
    end
  rescue
    ArgumentError -> false
  end

  def planned_stop?(conn, _reason) do
    :ets.delete(@table, conn)
    false
  rescue
    ArgumentError -> false
  end

  @doc """
  Consumes the record for `conn`. True when its session grant expired within the window and it
  exited with `reason` `"connection closed"`, so its exit is the planned reconnect rather than
  a failure.
  """
  @spec take(pid(), term()) :: boolean()
  def take(conn, reason) do
    case :ets.take(@table, conn) do
      [{^conn, _owner, at}] -> reason == @closed and fresh?(at)
      [] -> false
    end
  rescue
    ArgumentError -> false
  end

  @doc """
  Consumes the records of the connections `owner` started, whose connection exited with
  `reason`. True when that reason is `"connection closed"` and one of them had its session
  grant expire within the window.
  """
  @spec take_owned_by(pid(), term()) :: boolean()
  def take_owned_by(owner, reason) do
    records = :ets.match_object(@table, {:_, owner, :_})
    Enum.each(records, &:ets.delete_object(@table, &1))
    reason == @closed and Enum.any?(records, fn {_conn, _owner, at} -> fresh?(at) end)
  rescue
    ArgumentError -> false
  end

  # The process that started this one: a registered name or a pid, per `proc_lib`.
  defp owner do
    case Process.get(:"$ancestors", []) do
      [owner | _] -> GenServer.whereis(owner)
      _ -> nil
    end
  end

  defp fresh?(at), do: at >= now_ms() - @window_ms

  defp now_ms, do: System.monotonic_time(:millisecond)
end
