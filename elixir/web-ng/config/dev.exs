import Config

parse_positive_integer = fn value, default ->
  case Integer.parse(to_string(value || "")) do
    {parsed, ""} when parsed > 0 -> parsed
    _ -> default
  end
end

parse_log_level = fn value ->
  case String.downcase(to_string(value || "")) do
    "debug" -> :debug
    "info" -> :info
    "warning" -> :warning
    "error" -> :error
    _ -> nil
  end
end

# Configure your database
cnpg_ssl_mode = System.get_env("CNPG_SSL_MODE", "disable")
cnpg_ssl_enabled = cnpg_ssl_mode != "disable"
cnpg_hostname = System.get_env("CNPG_HOST", "localhost")
cnpg_tls_server_name = System.get_env("CNPG_TLS_SERVER_NAME", cnpg_hostname)
cnpg_pool_size = parse_positive_integer.(System.get_env("CNPG_POOL_SIZE"), 10)
cnpg_queue_target = parse_positive_integer.(System.get_env("CNPG_QUEUE_TARGET_MS"), 15_000)
cnpg_queue_interval = parse_positive_integer.(System.get_env("CNPG_QUEUE_INTERVAL_MS"), 15_000)
phx_port = parse_positive_integer.(System.get_env("PHX_PORT"), 4000)

cnpg_cert_dir = System.get_env("CNPG_CERT_DIR", "")

cnpg_ca_file =
  System.get_env(
    "CNPG_CA_FILE",
    if(cnpg_cert_dir == "", do: "", else: Path.join(cnpg_cert_dir, "root.pem"))
  )

cnpg_cert_file =
  System.get_env(
    "CNPG_CERT_FILE",
    if(cnpg_cert_dir == "", do: "", else: Path.join(cnpg_cert_dir, "workstation.pem"))
  )

cnpg_key_file =
  System.get_env(
    "CNPG_KEY_FILE",
    if(cnpg_cert_dir == "", do: "", else: Path.join(cnpg_cert_dir, "workstation-key.pem"))
  )

cnpg_verify_peer = cnpg_ssl_mode in ~w(verify-ca verify-full)

cnpg_ssl_opts =
  [verify: if(cnpg_verify_peer, do: :verify_peer, else: :verify_none)]
  |> then(fn opts ->
    if cnpg_verify_peer and cnpg_ca_file != "" do
      Keyword.put(opts, :cacertfile, cnpg_ca_file)
    else
      opts
    end
  end)
  |> then(fn opts ->
    if cnpg_cert_file != "" and cnpg_key_file != "" do
      opts
      |> Keyword.put(:certfile, cnpg_cert_file)
      |> Keyword.put(:keyfile, cnpg_key_file)
    else
      opts
    end
  end)
  |> then(fn opts ->
    if cnpg_ssl_mode == "verify-full" and cnpg_tls_server_name != "" do
      opts
      |> Keyword.put(:server_name_indication, String.to_charlist(cnpg_tls_server_name))
      |> Keyword.put(:customize_hostname_check,
        match_fun: :public_key.pkix_verify_hostname_match_fun(:https)
      )
    else
      opts
    end
  end)

# Do not include metadata nor timestamps in development logs
config :logger, :default_handler, formatter: {ServiceRadar.Logging.ConsoleFormatter, %{format: "[$level] $message\n"}}

if log_level = parse_log_level.(System.get_env("SERVICERADAR_LOCAL_LOG_LEVEL")) do
  config :logger, level: log_level
end

asset_watchers =
  case "SERVICERADAR_WEB_NG_ASSET_WATCHERS" |> System.get_env("true") |> String.downcase() do
    "false" ->
      []

    "0" ->
      []

    "no" ->
      []

    _ ->
      [
        esbuild: {Esbuild, :install_and_run, [:serviceradar_web_ng, ~w(--sourcemap=inline --watch)]},
        esbuild_theme_init: {Esbuild, :install_and_run, [:theme_init, ~w(--watch)]},
        tailwind: {Tailwind, :install_and_run, [:serviceradar_web_ng, ~w(--watch)]}
      ]
  end

code_reloader? =
  case "SERVICERADAR_WEB_NG_CODE_RELOADER" |> System.get_env("true") |> String.downcase() do
    "false" -> false
    "0" -> false
    "no" -> false
    _ -> true
  end

live_reload? =
  case "SERVICERADAR_WEB_NG_LIVE_RELOAD" |> System.get_env("true") |> String.downcase() do
    "false" -> false
    "0" -> false
    "no" -> false
    _ -> true
  end

# Initialize plugs at runtime for faster development compilation
config :phoenix, :plug_init_mode, :runtime

# Set a higher stacktrace during development. Avoid configuring such
# in production as building large stacktraces may be expensive.
config :phoenix, :stacktrace_depth, 20

config :phoenix_live_view,
  # Include debug annotations and locations in rendered markup.
  # Changing this configuration will require mix clean and a full recompile.
  debug_heex_annotations: true,
  debug_attributes: true,
  # Enable helpful, but potentially expensive runtime checks
  enable_expensive_runtime_checks: true

# Configure ServiceRadar.Mailer (used by AshAuthentication in serviceradar_core)
config :serviceradar_core, ServiceRadar.Mailer, adapter: Swoosh.Adapters.Local

# Configure ServiceRadar.Repo from serviceradar_core
config :serviceradar_core, ServiceRadar.Repo,
  username: System.get_env("CNPG_USERNAME", "postgres"),
  password: System.get_env("CNPG_PASSWORD", "postgres"),
  hostname: cnpg_hostname,
  port: String.to_integer(System.get_env("CNPG_PORT", "5432")),
  database: System.get_env("CNPG_DATABASE", "serviceradar_web_ng_dev"),
  ssl: if(cnpg_ssl_enabled, do: cnpg_ssl_opts, else: false),
  stacktrace: true,
  show_sensitive_data_on_connection_error: true,
  pool_size: cnpg_pool_size,
  queue_target: cnpg_queue_target,
  queue_interval: cnpg_queue_interval,
  parameters: [search_path: System.get_env("CNPG_SEARCH_PATH", "platform, public")],
  types: ServiceRadar.PostgresTypes

# Do not open a datasvc gRPC client in local Phoenix unless explicitly configured.
# Default host "datasvc:50057" is unreachable on a laptop and only spams reconnect
# warnings. In-cluster / scripts/dev-with-k8s-db.sh can set DATASVC_ENABLED=true
# (and DATASVC_ADDRESS) when KV/object-store is needed.
config :serviceradar_core, :datasvc_enabled, false

# Set env for serviceradar_core (enables Vault fallback key in dev)
config :serviceradar_core, env: :dev

config :serviceradar_web_ng, ServiceRadarWebNG.Auth.Guardian,
  secret_key: "dev_token_signing_secret_at_least_32_chars_long!"

# For development, we disable any cache and enable
# debugging and code reloading.
#
# The watchers configuration can be used to run external
# watchers to your application. For example, we can use it
# to bundle .js and .css sources.
config :serviceradar_web_ng, ServiceRadarWebNGWeb.Endpoint,
  # Binding to loopback ipv4 address prevents access from other machines.
  # Change to `ip: {0, 0, 0, 0}` to allow access from other machines.
  http: [ip: {0, 0, 0, 0}, port: phx_port],
  check_origin: false,
  code_reloader: code_reloader?,
  debug_errors: true,
  # Fixed secret for development - prevents session issues when server restarts
  # In production, this MUST be set via SECRET_KEY_BASE environment variable
  # ## SSL Support
  #
  # In order to use HTTPS in development, a self-signed
  # certificate can be generated by running the following
  # Mix task:
  #
  #     mix phx.gen.cert
  #
  # Run `mix help phx.gen.cert` for more information.
  #
  # The `http:` config above can be replaced with:
  #
  #     https: [
  #       port: 4001,
  #       cipher_suite: :strong,
  #       keyfile: "priv/cert/selfsigned_key.pem",
  #       certfile: "priv/cert/selfsigned.pem"
  #     ],
  #
  # If desired, both `http:` and `https:` keys can be
  # configured to run both http and https servers on
  # different ports.
  secret_key_base:
    System.get_env("DEV_SECRET_KEY_BASE") ||
      System.get_env("SECRET_KEY_BASE") ||
      "dev_secret_key_base_must_be_at_least_64_chars_long_for_development_only!",
  # Reload browser tabs when matching files change.
  watchers: asset_watchers

if live_reload? do
  config :serviceradar_web_ng, ServiceRadarWebNGWeb.Endpoint,
    live_reload: [
      web_console_logger: true,
      patterns: [
        # Static assets, except user uploads
        ~r"priv/static/(?!uploads/).*\.(js|css|png|jpeg|jpg|gif|svg)$",
        # Gettext translations
        ~r"priv/gettext/.*\.po$",
        # Router, Controllers, LiveViews and LiveComponents
        ~r"lib/serviceradar_web_ng_web/router\.ex$",
        ~r"lib/serviceradar_web_ng_web/(controllers|live|components)/.*\.(ex|heex)$"
      ]
    ]
else
  config :serviceradar_web_ng, ServiceRadarWebNGWeb.Endpoint, live_reload: []
end

# API authentication for CLI tools
# In production, use proper secrets management
config :serviceradar_web_ng, :api_auth, api_keys: [System.get_env("SERVICERADAR_API_KEY", "dev-api-key-for-testing")]
config :serviceradar_web_ng, :base_url, System.get_env("BASE_URL", "http://192.168.2.134:4000")

# AshAuthentication token signing secret for development
config :serviceradar_web_ng,
       :token_signing_secret,
       "dev_token_signing_secret_at_least_32_chars_long!"

# Enable dev routes for dashboard and mailbox
config :serviceradar_web_ng, dev_routes: true

# Disable swoosh api client as it is only required for production adapters.
config :swoosh, :api_client, false
