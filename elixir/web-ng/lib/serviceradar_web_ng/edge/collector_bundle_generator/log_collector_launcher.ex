defmodule ServiceRadarWebNG.Edge.CollectorBundleGenerator.LogCollectorLauncher do
  @moduledoc false

  alias ServiceRadar.Edge.ManagedComponentNatsPermissions
  alias ServiceRadarWebNG.Edge.CollectorBundleGenerator.NatsConnection

  @certs %{
    cert_file: "/etc/serviceradar/certs/collector.pem",
    key_file: "/etc/serviceradar/certs/collector-key.pem",
    ca_file: "/etc/serviceradar/certs/ca-chain.pem"
  }

  def render(type, url, opts) when type in [:flowgger, :otel] do
    """
    [flowgger]
    enabled = #{type == :flowgger}
    config_file = "/etc/serviceradar/flowgger.toml"

    [otel]
    enabled = #{type == :otel}
    config_file = "/etc/serviceradar/otel.toml"

    [health]
    listen_addr = "127.0.0.1:50044"
    """ <> rules(type, url, opts)
  end

  defp rules(:otel, _, _), do: ""

  defp rules(:flowgger, url, opts) do
    tls = opts[:managed_tls] || @certs
    # A leaf stores syslog in its own domain. The rules bucket lives at the hub.
    domain = if opts[:jetstream_domain], do: ManagedComponentNatsPermissions.hub_jetstream_domain()
    creds = if is_nil(opts[:managed_tls]), do: NatsConnection.credentials_path()

    """

    [rules]
    stream_name = "events"
    subject = "logs.syslog"

    [rules.nats]
    url = #{Jason.encode!(url)}
    #{setting("domain", domain)}#{setting("creds_file", creds)}bucket = #{Jason.encode!(ManagedComponentNatsPermissions.zen_rule_bucket())}

    [rules.nats.tls]
    cert_file = #{Jason.encode!(tls.cert_file)}
    key_file = #{Jason.encode!(tls.key_file)}
    ca_file = #{Jason.encode!(tls.ca_file)}
    """ <>
      setting("cert_policy_file", opts[:policy_file]) <>
      setting("cert_policy_local_leaf_file", opts[:local_leaf_file])
  end

  defp setting(_key, nil), do: ""
  defp setting(key, value), do: "#{key} = #{Jason.encode!(value)}\n"
end
