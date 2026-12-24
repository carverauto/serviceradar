defmodule ServiceRadarWebNGWeb.Api.QueryController do
  use ServiceRadarWebNGWeb, :controller

  alias ServiceRadarWebNGWeb.Api.MobileErrors

  require Logger

  @unreachable [:connect_failed, :starrocks_mysql_not_started, :provider_unavailable]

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
  defp kind(_reason), do: :refused

  # SRQL error reasons are usually strings ("missing required field: query")
  # or atoms (:non_read_only_sql). `to_string/1` raises for other terms, turning
  # a clean 4xx into a 500, so those are inspected.
  defp format_error(reason) when is_binary(reason), do: reason
  defp format_error(reason) when is_atom(reason), do: to_string(reason)

  defp format_error(reason) do
    if String.Chars.impl_for(reason), do: to_string(reason), else: inspect(reason)
  end
end
