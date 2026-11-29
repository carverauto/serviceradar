defmodule ServiceRadar.NATS.BrokerErrorLogFilter do
  @moduledoc """
  Rewrites Gnat's `gnat_error_from_broker` reports into a complete log message
  that names the connection it came from, and reports a planned session grant
  expiry as one info line instead of a cascade of crash reports.

  Gnat reports a broker `-ERR` (for example a Permissions Violation naming the
  denied subject) with a bare `:error_logger.error_report/1` carrying only the
  message. Log exporters then render the report with an inspect limit, so the
  subject is cut off (`<<"Perm"...>>`) and nothing says which NATS identity was
  refused. This filter replaces that report with a plain string holding the
  full broker text plus the connection's name, endpoint and credential source.

  The filter runs in the Gnat process that received the `-ERR`, so the connection
  is named from that process: its registered name (`serviceradar_nats`, a
  publisher lane), or for an unregistered connection its pid and the process that
  opened it. The endpoint and credential source are the deployment's, given to
  `install/1`.

  A publish denial is also recorded in `ServiceRadar.NATS.PublishDenials` against the
  connection that received it, which is how a JetStream publish learns its PubAck timeout
  was a denial.

  `-ERR 'User Authentication Expired'` is the planned end of a session grant (see
  `ServiceRadar.NATS.SessionGrantExpiry`): it is logged at info and recorded, and the
  `"connection closed"` stop that follows is dropped from the connection's own crash
  reports and from `Gnat.ConnectionSupervisor`'s "connection failed" line. A close with no
  expiry before it is still reported as an error.
  """

  alias ServiceRadar.NATS.PublishDenials
  alias ServiceRadar.NATS.SessionGrantExpiry

  @filter_id :serviceradar_nats_broker_errors
  @closed "connection closed"
  @supervisor_closed ~s(connection failed "connection closed")

  @doc """
  Installs the filter as a primary logger filter. Safe to call repeatedly: the
  first identity (`:endpoint`, `:credentials`) is kept, and every caller passes
  the same deployment settings.
  """
  @spec install(keyword()) :: :ok
  def install(identity) when is_list(identity) do
    case :logger.add_primary_filter(@filter_id, {&__MODULE__.filter/2, Map.new(identity)}) do
      :ok -> :ok
      {:error, {:already_exist, @filter_id}} -> :ok
    end
  end

  @doc false
  def filter(%{msg: {:report, report}} = event, identity) do
    case broker_error_message(report) do
      {:ok, message} -> broker_error(event, message, identity)
      :error -> connection_stop(report)
    end
  end

  def filter(%{msg: {:string, text}, meta: %{mfa: {Gnat.ConnectionSupervisor, _, _}}}, _identity) do
    if IO.chardata_to_string(text) == @supervisor_closed and
         SessionGrantExpiry.take_owned_by(self()) do
      :stop
    else
      :ignore
    end
  end

  def filter(_event, _identity), do: :ignore

  defp broker_error(event, message, identity) do
    PublishDenials.note(self(), message)
    connection = connection_label()
    endpoint = identity_value(identity, :endpoint)
    credentials = identity_value(identity, :credentials)

    meta =
      event
      |> Map.get(:meta, %{})
      |> Map.merge(%{
        nats_connection: connection,
        nats_endpoint: endpoint,
        nats_credentials: credentials
      })

    if session_grant_expired?(message) do
      SessionGrantExpiry.mark()

      text =
        "NATS session grant expired on connection #{connection} " <>
          "(#{endpoint}, credentials: #{credentials}); reconnecting to re-authenticate"

      %{event | level: :info, msg: {:string, text}, meta: meta}
    else
      text =
        "NATS broker error on connection #{connection} " <>
          "(#{endpoint}, credentials: #{credentials}): " <>
          message

      %{event | msg: {:string, text}, meta: meta}
    end
  end

  # The terminate and crash reports of a connection process stopping because the broker
  # closed it right after expiring its grant.
  defp connection_stop(report) do
    if stop_reason(report) == @closed and SessionGrantExpiry.closing_after_expiry?(self()) do
      :stop
    else
      :ignore
    end
  end

  defp stop_reason(%{label: {:gen_server, :terminate}, reason: reason}), do: reason

  defp stop_reason(%{label: {:proc_lib, :crash}, report: [info | _]}) when is_list(info) do
    case Keyword.get(info, :error_info) do
      {_class, reason, _stacktrace} -> reason
      _ -> nil
    end
  end

  defp stop_reason(_report), do: nil

  defp connection_label do
    case Process.info(self(), :registered_name) do
      {:registered_name, name} when is_atom(name) ->
        to_string(name)

      _ ->
        case Process.get(:"$ancestors", []) do
          [owner | _] -> "#{inspect(self())} opened by #{inspect(owner)}"
          _ -> inspect(self())
        end
    end
  end

  defp session_grant_expired?(message) when is_binary(message) do
    String.trim(message) == "User Authentication Expired"
  end

  defp session_grant_expired?(_message), do: false

  defp broker_error_message(%{label: {:error_logger, :error_report}, report: report}),
    do: broker_error_message(report)

  defp broker_error_message(report) when is_list(report) do
    if Keyword.keyword?(report) and Keyword.get(report, :type) == :gnat_error_from_broker do
      {:ok, to_text(Keyword.get(report, :message))}
    else
      :error
    end
  end

  defp broker_error_message(_report), do: :error

  defp to_text(message) when is_binary(message), do: message
  defp to_text(message), do: inspect(message, limit: :infinity, printable_limit: :infinity)

  defp identity_value(identity, key), do: identity |> Map.get(key, "unknown") |> to_string()
end
