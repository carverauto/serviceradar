defmodule ServiceRadar.BootConfig.Telemetry do
  @moduledoc false

  import Config

  alias ServiceRadar.EventWriter.Config
  alias ServiceRadar.EventWriter.Config.Subscriptions

  def configure(mode) when mode in [:core, :release] do
    if ServiceRadar.TelemetryWriter.Supervisor.enabled_from_env?() do
      config :serviceradar_core, :telemetry_writer, enabled: true
      configure_jetstream(mode)
    end
  end

  # Core provisions streams and durables for the Rust writer. A separate
  # broker must never inherit TLS identity or credentials for the Core broker.
  defp configure_jetstream(mode) do
    present_env = fn name ->
      case name |> System.get_env("") |> String.trim() do
        "" -> nil
        value -> value
      end
    end

    {event_writer_nats_url, event_writer_tls, event_writer_server_name, event_writer_creds} =
      case present_env.("EVENT_WRITER_NATS_URL") do
        nil ->
          {present_env.("NATS_URL") || "nats://localhost:4222",
           present_env.("EVENT_WRITER_NATS_TLS") || present_env.("NATS_TLS") || "false",
           present_env.("EVENT_WRITER_NATS_SERVER_NAME") || present_env.("NATS_SERVER_NAME") ||
             "nats.serviceradar",
           present_env.("EVENT_WRITER_NATS_CREDS_FILE") || present_env.("NATS_CREDS_FILE")}

        url ->
          {url, present_env.("EVENT_WRITER_NATS_TLS") || "false",
           present_env.("EVENT_WRITER_NATS_SERVER_NAME") || "nats.serviceradar",
           present_env.("EVENT_WRITER_NATS_CREDS_FILE")}
      end

    if event_writer_creds == nil do
      raise """
      Telemetry NATS credentials are required when TELEMETRY_WRITER_ENABLED=true.
      Set NATS_CREDS_FILE (shared with core), or EVENT_WRITER_NATS_CREDS_FILE together
      with EVENT_WRITER_NATS_URL for a separate server.
      """
    end

    nats_uri = URI.parse(event_writer_nats_url)

    nats_tls_enabled = event_writer_tls in ~w(true 1 yes)
    cert_dir = System.get_env("SPIFFE_CERT_DIR", "/etc/serviceradar/certs")

    nats_tls_config =
      if nats_tls_enabled do
        [
          verify: :verify_peer,
          cacertfile: Path.join(cert_dir, "root.pem"),
          certfile: Path.join(cert_dir, "core.pem"),
          keyfile: Path.join(cert_dir, "core-key.pem"),
          server_name_indication: String.to_charlist(event_writer_server_name)
        ]
      else
        false
      end

    config :serviceradar_core, ServiceRadar.EventWriter,
      nats: [
        host: nats_uri.host || "localhost",
        port: nats_uri.port || 4222,
        user: System.get_env("EVENT_WRITER_NATS_USER"),
        password: {:system, "EVENT_WRITER_NATS_PASSWORD"},
        creds_file: event_writer_creds,
        tls: nats_tls_config
      ],
      consumer_name: System.get_env("EVENT_WRITER_CONSUMER_NAME", "serviceradar-event-writer"),
      jetstream_sizes: Config.jetstream_sizes_from_env!(),
      streams: Subscriptions.runtime_streams(mode),
      flow_streams: Config.default_flow_streams()
  end
end
