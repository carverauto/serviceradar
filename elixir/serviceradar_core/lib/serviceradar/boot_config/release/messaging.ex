defmodule ServiceRadar.BootConfig.Release.Messaging do
  @moduledoc false

  import Config

  alias ServiceRadar.EventWriter.Config

  def configure do
    nats_enabled = System.get_env("NATS_ENABLED", "false") in ~w(true 1 yes)

    if nats_enabled do
      nats_creds_file = System.get_env("NATS_CREDS_FILE")

      if nats_creds_file in [nil, ""] do
        raise """
        NATS_CREDS_FILE is required when NATS_ENABLED=true.
        Generate or provision JWT credentials and set NATS_CREDS_FILE.
        """
      end

      nats_url = System.get_env("NATS_URL", "nats://localhost:4222")
      nats_uri = URI.parse(nats_url)

      nats_tls_enabled = System.get_env("NATS_TLS", "false") in ~w(true 1 yes)
      cert_dir = System.get_env("SPIFFE_CERT_DIR", "/etc/serviceradar/certs")
      nats_server_name = System.get_env("NATS_SERVER_NAME", "nats.serviceradar")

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
    end

    # EventWriter configuration (NATS JetStream → CNPG consumer).
    # Default ON when EventWriter's resolved NATS creds are present (matching
    # serviceradar_core/config/runtime.exs) so Compose or Helm deployments that
    # wire NATS_CREDS_FILE without repeating EVENT_WRITER_ENABLED still persist
    # telemetry. Stays OFF when no creds are configured or when explicitly disabled.
    present_env = fn name ->
      case name |> System.get_env("") |> String.trim() do
        "" -> nil
        value -> value
      end
    end

    {nats_url, event_writer_tls, event_writer_server_name, event_writer_creds} =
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

    event_writer_enabled = Config.enabled_from_env(event_writer_creds != nil)

    telemetry_writer_enabled =
      case System.get_env("TELEMETRY_WRITER_ENABLED") do
        nil -> false
        value -> String.downcase(String.trim(value)) in ["1", "true", "yes", "on"]
      end

    if telemetry_writer_enabled do
      config :serviceradar_core, :telemetry_writer, enabled: true
    end

    if event_writer_enabled or telemetry_writer_enabled do
      # EventWriter uses core's NATS connection (NATS_URL, NATS_TLS, NATS_SERVER_NAME,
      # NATS_CREDS_FILE) unless EVENT_WRITER_NATS_URL names a separate server. A default chart
      # install sets only the NATS_* variables; without this fallback EventWriter dialed
      # localhost and stored no telemetry. When EVENT_WRITER_NATS_URL is set, every
      # EVENT_WRITER_NATS_* setting applies as given, so a writer pointed at another server
      # never inherits core's TLS or credentials.
      if event_writer_creds == nil do
        raise """
        EventWriter NATS credentials are required when EVENT_WRITER_ENABLED=true or TELEMETRY_WRITER_ENABLED=true.
        Set NATS_CREDS_FILE (shared with core), or EVENT_WRITER_NATS_CREDS_FILE together
        with EVENT_WRITER_NATS_URL for a separate server.
        """
      end

      nats_uri = URI.parse(nats_url)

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
        enabled: event_writer_enabled,
        nats: [
          host: nats_uri.host || "localhost",
          port: nats_uri.port || 4222,
          user: System.get_env("EVENT_WRITER_NATS_USER"),
          password: {:system, "EVENT_WRITER_NATS_PASSWORD"},
          creds_file: event_writer_creds,
          tls: nats_tls_config
        ],
        batch_size: String.to_integer(System.get_env("EVENT_WRITER_BATCH_SIZE") || "100"),
        batch_timeout: String.to_integer(System.get_env("EVENT_WRITER_BATCH_TIMEOUT") || "1000"),
        consumer_name: System.get_env("EVENT_WRITER_CONSUMER_NAME", "serviceradar-event-writer"),
        consumer_pull_batch_size:
          String.to_integer(System.get_env("EVENT_WRITER_CONSUMER_PULL_BATCH_SIZE") || "16"),
        # JetStream sizes of every stream EventWriter creates, from
        # SERVICERADAR_JS_<STREAM>_MAX_BYTES and the SERVICERADAR_JS_{EVENTS,FLOWS,
        # ARANCINI_CAUSAL}_FALLBACK_{MAX_BYTES,REPLICAS} fallbacks (the Helm chart
        # renders them from the budget it checked). Unset or blank means the
        # compiled default; any other non-positive or non-integer value fails boot
        # naming the variable. Config.load/0 applies them to the streams below.
        jetstream_sizes: Config.jetstream_sizes_from_env!(),
        streams: ServiceRadar.EventWriter.Config.Subscriptions.runtime_streams(:release),
        # Dedicated demand domain for raw flows on JetStream stream `flows`.
        # Optional EVENT_WRITER_FLOW_* tuning is applied below only when set so
        # per-stream custom values are not clobbered by release defaults.
        flow_streams: Config.default_flow_streams()

      # Optional flow pipeline overrides (env only — never inject hard-coded defaults).
      if v = System.get_env("EVENT_WRITER_FLOW_CONSUMER_PULL_BATCH_SIZE") do
        config :serviceradar_core, ServiceRadar.EventWriter,
          flow_consumer_pull_batch_size: String.to_integer(v)
      end

      if v = System.get_env("EVENT_WRITER_FLOW_MAX_ACK_PENDING") do
        config :serviceradar_core, ServiceRadar.EventWriter,
          flow_max_ack_pending: String.to_integer(v)
      end

      if v = System.get_env("EVENT_WRITER_FLOW_PULL_EXPIRES_NS") do
        config :serviceradar_core, ServiceRadar.EventWriter,
          flow_pull_expires_ns: String.to_integer(v)
      end

      config :serviceradar_core, :event_writer_enabled, event_writer_enabled

      config :serviceradar_core,
             :host_slice_subscriber_enabled,
             event_writer_enabled and
               System.get_env("EVENT_WRITER_HOST_SLICE_SUBSCRIBER_ENABLED", "false") in ~w(true 1 yes)
    end
  end
end
