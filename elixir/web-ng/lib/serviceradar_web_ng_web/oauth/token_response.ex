defmodule ServiceRadarWebNGWeb.OAuth.TokenResponse do
  @moduledoc "JSON responses shared by the authorization-code and revocation endpoints."

  import Phoenix.Controller, only: [json: 2]
  import Plug.Conn

  alias ServiceRadarWebNGWeb.Plugs.RateLimit
  alias ServiceRadarWebNGWeb.SignInLimits

  @doc "Counts one request for the known grant or code in `found`, or else as a bad one of the caller's address."
  @spec rate_limit(Plug.Conn.t(), atom(), {:ok, term()} | {:error, atom()}) :: :ok | {:rate_limited, pos_integer()}
  def rate_limit(conn, bucket, found) do
    case RateLimit.take(conn, SignInLimits.oauth(conn, bucket, found)) do
      {:ok, _conn} -> :ok
      {:error, retry_after} -> {:rate_limited, retry_after}
    end
  end

  @spec tokens(Plug.Conn.t(), map()) :: Plug.Conn.t()
  def tokens(conn, tokens), do: conn |> no_store() |> json(tokens)

  @spec error(Plug.Conn.t(), term()) :: Plug.Conn.t()
  def error(conn, {:rate_limited, retry_after}) do
    conn
    |> put_resp_header("retry-after", to_string(retry_after))
    |> error(429, "slow_down", "Too many authentication attempts. Please try again later.")
  end

  def error(conn, {:error, :invalid_client}), do: error(conn, 401, "invalid_client", "Invalid client")

  def error(conn, {:error, :invalid_grant}),
    do: error(conn, 400, "invalid_grant", "Invalid or expired authorization grant")

  def error(conn, {:error, :client_disabled}),
    do: error(conn, 400, "unsupported_grant_type", "This client is not enabled on this installation")

  def error(conn, {:error, :temporarily_unavailable}),
    do: error(conn, 503, "temporarily_unavailable", "Try again shortly")

  def error(conn, {:error, _reason}), do: error(conn, 400, "invalid_request", "Invalid token request")

  defp error(conn, status, error, description) do
    conn
    |> no_store()
    |> put_status(status)
    |> json(%{error: error, error_description: description})
  end

  defp no_store(conn) do
    conn
    |> put_resp_header("cache-control", "no-store")
    |> put_resp_header("pragma", "no-cache")
  end
end
