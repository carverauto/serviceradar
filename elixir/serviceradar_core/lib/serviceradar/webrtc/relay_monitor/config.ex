defmodule ServiceRadar.WebRTC.RelayMonitor.Config do
  @moduledoc """
  Where the status documents of the TURN relay are collected.

  The release environment sets one value, `SERVICERADAR_WEBRTC_RELAY_STATUS_ADDRESS`,
  as `host:port`. The host is a DNS name that resolves to one address per relay: a
  headless Service in Kubernetes, the service name in Docker Compose. Unset means that
  no relay is monitored: nothing is collected, published, seeded or logged.
  """

  @app :serviceradar_core
  @key ServiceRadar.WebRTC.RelayMonitor
  @host ~r/\A[A-Za-z0-9](?:[A-Za-z0-9._-]{0,251}[A-Za-z0-9])?\.?\z/

  @type target :: %{host: String.t(), port: :inet.port_number()}

  @doc """
  Builds the application configuration from the environment value. Raises on a malformed
  one, so that a typing error stops the boot instead of leaving the relay unwatched.
  """
  @spec load!(String.t() | nil) :: keyword()
  def load!(value) when value in [nil, ""], do: [target: nil]

  def load!(value) when is_binary(value) do
    with [host, port] <- String.split(value, ":"),
         true <- Regex.match?(@host, host),
         {port, ""} when port in 1..65_535 <- Integer.parse(port) do
      [target: %{host: host, port: port}]
    else
      _invalid ->
        raise ArgumentError, "WebRTC relay status address must be host:port"
    end
  end

  @doc "The configured target, or nil when no relay is monitored."
  @spec target() :: target() | nil
  def target, do: @app |> Application.get_env(@key, []) |> Keyword.get(:target)
end
