defmodule ServiceRadar.BootConfig.Core.Messaging do
  @moduledoc false

  import Config

  def configure do
    # Core NATS connection configuration
    nats_enabled = System.get_env("NATS_ENABLED", "false") in ~w(true 1 yes)
    nats_url = System.get_env("NATS_URL", "nats://localhost:4222")
    nats_uri = URI.parse(nats_url)
    nats_tls_enabled = System.get_env("NATS_TLS", "false") in ~w(true 1 yes)
    nats_server_name = System.get_env("NATS_SERVER_NAME", "nats.serviceradar")
    cert_dir = System.get_env("SPIFFE_CERT_DIR", "/etc/serviceradar/certs")
    nats_creds_file = System.get_env("NATS_CREDS_FILE")

    if nats_enabled && nats_creds_file in [nil, ""] do
      raise """
      NATS_CREDS_FILE is required for NATS JWT auth.
      Generate or provision JWT credentials and set NATS_CREDS_FILE.
      """
    end

    nats_tls_config =
      if nats_tls_enabled do
        [
          verify: :verify_peer,
          cacertfile: Path.join(cert_dir, "root.pem"),
          certfile: Path.join(cert_dir, "core.pem"),
          keyfile: Path.join(cert_dir, "core-key.pem"),
          server_name_indication: String.to_charlist(nats_server_name)
        ]
      else
        false
      end

    config :serviceradar_core, ServiceRadar.NATS.Connection,
      host: nats_uri.host || "localhost",
      port: nats_uri.port || 4222,
      user: System.get_env("NATS_USER"),
      password: {:system, "NATS_PASSWORD"},
      creds_file: nats_creds_file,
      tls: nats_tls_config

    ServiceRadar.BootConfig.Telemetry.configure(:core)
  end
end
