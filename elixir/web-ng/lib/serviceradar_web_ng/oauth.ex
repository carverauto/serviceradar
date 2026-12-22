defmodule ServiceRadarWebNG.OAuth do
  @moduledoc """
  Shared helpers for the authorization-code + PKCE server.

  First-party clients are declared in `ServiceRadarWebNG.OAuth.Client`.
  MCP-only resource metadata lives in `ServiceRadarWebNG.Mcp.OAuth`.
  """

  use Boundary,
    top_level?: true,
    deps: [
      ServiceRadarWebNG,
      ServiceRadarWebNG.Accounts,
      ServiceRadarWebNG.Auth
    ],
    exports: :all

  @code_ttl_seconds 600
  @access_ttl_seconds 3600

  @spec code_ttl_seconds() :: pos_integer()
  def code_ttl_seconds, do: @code_ttl_seconds

  @spec access_ttl_seconds() :: pos_integer()
  def access_ttl_seconds, do: @access_ttl_seconds

  @spec issuer(Plug.Conn.t()) :: String.t()
  def issuer(%Plug.Conn{} = conn) do
    scheme = to_string(conn.scheme || "https")
    host = conn.host || "localhost"
    port = conn.port

    cond do
      scheme == "https" and port in [nil, 443] -> "#{scheme}://#{host}"
      scheme == "http" and port in [nil, 80] -> "#{scheme}://#{host}"
      is_integer(port) -> "#{scheme}://#{host}:#{port}"
      true -> "#{scheme}://#{host}"
    end
  end

  @spec sha256_hex(binary()) :: String.t()
  def sha256_hex(value) when is_binary(value) do
    :sha256
    |> :crypto.hash(value)
    |> Base.encode16(case: :lower)
  end

  @spec random_token() :: String.t()
  def random_token do
    32
    |> :crypto.strong_rand_bytes()
    |> Base.url_encode64(padding: false)
  end
end
