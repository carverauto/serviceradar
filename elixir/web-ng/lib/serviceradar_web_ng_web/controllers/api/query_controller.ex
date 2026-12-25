defmodule ServiceRadarWebNGWeb.Api.QueryController do
  use ServiceRadarWebNGWeb, :controller

  alias ServiceRadarWebNGWeb.Api.MobileErrors

  require Logger

  @unreachable [:connect_failed, :starrocks_mysql_not_started, :provider_unavailable]
  @internal_atoms [
    :invalid_srql_translation,
    :unsupported_read_model,
    :empty_sql,
    :non_read_only_sql,
    :multiple_sql_statements_not_allowed,
    :invalid_provider_response,
    :reader_error,
    :not_configured
  ]
  @internal_error_pattern ~r/(?:\b(?:postgrex|dbconnection|postgres|pq:|sql\s+error|database\s+error|nif\b|panic|econnrefused|connection\s+refused|pool\s+timeout)\b|\bERROR\s+[0-9A-Z]{5}\b|relation\s+"[^"]+"\s+does\s+not\s+exist|column\s+"[^"]+"\s+does\s+not\s+exist|function\s+[^\s]+\s+does\s+not\s+exist|syntax\s+error\s+at\s+or\s+near|\bplatform\.[a-z_]+|\bSELECT\b.+\bFROM\b|\binternal\s+error\b|\bconfiguration\s+error:|failed\s+to\s+encode\s+SRQL\s+translation|permission\s+denied\s+for\b|operator\s+does\s+not\s+exist|type\s+"[^"]+"\s+does\s+not\s+exist|deadlock\s+detected|too\s+many\s+clients|\bFATAL:|unknown\s+column\b|table\s+'[^']+'\s+doesn't\s+exist|\bdgraph|unknown\s+trace\s+layout)/is

  def execute(conn, params) do
    case ServiceRadarWebNG.Api.Access.execute_query(conn.assigns[:current_scope], params) do
      {:ok, response} ->
        json(conn, response)

      {:error, :forbidden} ->
        conn
        |> put_status(:forbidden)
        |> json(%{"error" => "forbidden", "message" => "You do not have permission to query this entity"})

      {:error, reason} ->
        refuse(conn, reason, kind(reason))
    end
  end

  defp refuse(conn, reason, :refused), do: bad_request(conn, format_error(reason))

  defp refuse(conn, _reason, :too_long), do: bad_request(conn, "The query took too long. Choose a shorter time range.")

  # The client can do nothing about these, and their text names internals.
  defp refuse(conn, reason, :failed) do
    Logger.warning("SRQL query failed: #{inspect(reason)}")
    MobileErrors.unavailable(conn)
  end

  defp bad_request(conn, message), do: conn |> put_status(:bad_request) |> json(%{"error" => message})

  defp kind(:deadline), do: :too_long
  defp kind(%Postgrex.Error{postgres: %{code: :query_canceled}}), do: :too_long

  # StarRocks has no error code of its own for a statement over its `query_timeout`.
  defp kind({:starrocks_mysql, message}) do
    if message =~ ~r/timeout/i, do: :too_long, else: :failed
  end

  defp kind(reason) when is_exception(reason) or is_tuple(reason) or reason in @unreachable, do: :failed
  defp kind(reason) when reason in @internal_atoms, do: :failed
  defp kind(reason) when is_binary(reason), do: if(internal_error_text?(reason), do: :failed, else: :refused)
  defp kind(reason) when is_atom(reason), do: :refused
  defp kind(_reason), do: :failed

  defp internal_error_text?(message), do: Regex.match?(@internal_error_pattern, message)

  # SRQL error reasons are usually strings ("missing required field: query")
  # or atoms (:cursor_expired). `to_string/1` raises for other terms, turning
  # a clean 4xx into a 500, so those are inspected.
  defp format_error(reason) when is_binary(reason), do: reason
  defp format_error(reason) when is_atom(reason), do: to_string(reason)

  defp format_error(reason) do
    if String.Chars.impl_for(reason), do: to_string(reason), else: inspect(reason)
  end
end
