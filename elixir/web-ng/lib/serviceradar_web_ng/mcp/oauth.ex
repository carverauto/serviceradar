defmodule ServiceRadarWebNG.Mcp.OAuth do
  @moduledoc """
  MCP resource metadata and the MCP client-credentials switch.

  The authorization server itself is `ServiceRadarWebNG.OAuth.Server`.
  """

  alias ServiceRadarWebNG.OAuth

  @spec client_credentials_enabled?() :: boolean()
  def client_credentials_enabled? do
    ServiceRadar.Security.RuntimeFeatureSettingsRuntime.enabled?(:mcp_client_credentials_enabled)
  end

  @spec mcp_resource(Plug.Conn.t()) :: String.t()
  def mcp_resource(conn), do: OAuth.issuer(conn) <> "/mcp"

  @spec protected_resource_metadata_url(Plug.Conn.t()) :: String.t()
  def protected_resource_metadata_url(conn), do: OAuth.issuer(conn) <> "/.well-known/oauth-protected-resource"

  @spec www_authenticate(Plug.Conn.t(), keyword()) :: String.t()
  def www_authenticate(conn, opts \\ []) do
    parts = [
      ~s(Bearer realm="mcp"),
      ~s(resource_metadata="#{protected_resource_metadata_url(conn)}")
    ]

    parts =
      case Keyword.get(opts, :error) do
        nil -> parts
        error -> parts ++ [~s(error="#{error}")]
      end

    parts =
      case Keyword.get(opts, :scope) do
        nil -> parts
        scope -> parts ++ [~s(scope="#{scope}")]
      end

    Enum.join(parts, ", ")
  end
end
