defmodule ServiceRadar.BootConfig.Release.Database do
  @moduledoc false

  import Config

  alias ServiceRadar.BootConfig.Env

  def configure(cluster_enabled) do
    cloak_key =
      case System.get_env("CLOAK_KEY") do
        nil -> nil
        "" -> nil
        value -> value
      end ||
        case System.get_env("CLOAK_KEY_FILE") do
          nil ->
            nil

          "" ->
            nil

          path ->
            case File.read(path) do
              {:ok, contents} ->
                String.trim(contents)

              {:error, reason} ->
                raise "failed to read CLOAK_KEY_FILE #{path}: #{inspect(reason)}"
            end
        end ||
        raise """
        environment variable CLOAK_KEY (or CLOAK_KEY_FILE) is missing.
        This key is required for encrypting sensitive fields like email addresses.

        Generate a 32-byte key with:
          :crypto.strong_rand_bytes(32) |> Base.encode64()
        """

    # Core-elx is the cluster coordinator - it runs ClusterSupervisor and ClusterHealth
    cluster_coordinator =
      System.get_env("SERVICERADAR_CLUSTER_COORDINATOR", "true") in ~w(true 1 yes)

    plugin_storage_defaults = Application.get_env(:serviceradar_core, :plugin_storage, [])

    # Core mints the agent-facing plugin download URLs, so it honours the same
    # AGENT_PLUGIN_STORAGE_PUBLIC_URL override as web-ng and the agent gateway.
    agent_plugin_storage_public_url =
      Enum.find_value(["AGENT_PLUGIN_STORAGE_PUBLIC_URL", "PLUGIN_STORAGE_PUBLIC_URL"], fn name ->
        case System.get_env(name) do
          nil -> nil
          value -> if String.trim(value) == "", do: nil, else: String.trim(value)
        end
      end)

    plugin_storage_overrides =
      []
      |> then(fn acc ->
        case agent_plugin_storage_public_url do
          nil -> acc
          value -> Keyword.put(acc, :public_url, value)
        end
      end)
      |> then(fn acc ->
        case Env.secret("PLUGIN_STORAGE_SIGNING_SECRET", "PLUGIN_STORAGE_SIGNING_SECRET_FILE") do
          nil -> acc
          "" -> acc
          value -> Keyword.put(acc, :signing_secret, value)
        end
      end)
      |> then(fn acc ->
        case System.get_env("PLUGIN_STORAGE_DOWNLOAD_TTL_SECONDS") do
          nil ->
            acc

          "" ->
            acc

          value ->
            case Integer.parse(value) do
              {parsed, ""} -> Keyword.put(acc, :download_ttl_seconds, parsed)
              _ -> acc
            end
        end
      end)

    config :serviceradar_core,
      env: :prod,
      cloak_key: cloak_key,
      repo_enabled: System.get_env("SERVICERADAR_CORE_REPO_ENABLED", "true") in ~w(true 1 yes),
      control_repo_enabled: System.get_env("CONTROL_REPO_ENABLED", "true") in ~w(true 1 yes),
      vault_enabled: System.get_env("SERVICERADAR_CORE_VAULT_ENABLED", "true") in ~w(true 1 yes),
      registries_enabled:
        System.get_env("SERVICERADAR_CORE_REGISTRIES_ENABLED", "true") in ~w(true 1 yes),
      run_startup_migrations:
        System.get_env("SERVICERADAR_CORE_RUN_MIGRATIONS", "false") in ~w(true 1 yes),
      docs_bundle_loader_enabled:
        System.get_env("SERVICERADAR_DOCS_BUNDLE_LOADER_ENABLED", "true") in ~w(true 1 yes),
      docs_bundle_dir: System.get_env("SERVICERADAR_DOCS_BUNDLE_DIR"),
      cluster_enabled: cluster_enabled,
      cluster_coordinator: cluster_coordinator,
      # StatusHandler processes agent-gateway push results (sync ingestor, DIRE)
      status_handler_enabled: System.get_env("STATUS_HANDLER_ENABLED", "true") in ~w(true 1 yes)

    config :serviceradar_core_elx, :metrics,
      enabled: System.get_env("SERVICERADAR_CORE_METRICS_ENABLED", "true") in ~w(true 1 yes),
      ip: {0, 0, 0, 0},
      port: Env.integer("SERVICERADAR_CORE_METRICS_PORT", 9090)

    if plugin_storage_overrides != [] do
      config :serviceradar_core,
             :plugin_storage,
             Keyword.merge(plugin_storage_defaults, plugin_storage_overrides)
    end

    platform_sync_component_id =
      System.get_env("SERVICERADAR_PLATFORM_SYNC_COMPONENT_ID") || "platform-sync"

    database_url = System.get_env("DATABASE_URL")
    cnpg_host = System.get_env("CNPG_HOST")
    cnpg_port = String.to_integer(System.get_env("CNPG_PORT", "5432"))
    cnpg_database = System.get_env("CNPG_DATABASE", "serviceradar")
    cnpg_username = System.get_env("CNPG_USERNAME", "serviceradar")

    cnpg_password =
      case System.get_env("CNPG_PASSWORD_FILE") do
        nil ->
          System.get_env("CNPG_PASSWORD", "serviceradar")

        path ->
          case File.read(path) do
            {:ok, value} ->
              value = String.trim(value)
              if value == "", do: System.get_env("CNPG_PASSWORD", "serviceradar"), else: value

            {:error, _} ->
              System.get_env("CNPG_PASSWORD", "serviceradar")
          end
      end

    cnpg_ssl_mode = System.get_env("CNPG_SSL_MODE", "disable")
    cnpg_ssl_enabled = cnpg_ssl_mode != "disable"
    cnpg_tls_server_name = System.get_env("CNPG_TLS_SERVER_NAME", cnpg_host || "")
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

    maybe_ipv6 = if System.get_env("ECTO_IPV6") in ~w(true 1), do: [:inet6], else: []

    parse_optional_int_env = fn env_name ->
      case System.get_env(env_name) do
        nil ->
          nil

        "" ->
          nil

        value ->
          case Integer.parse(value) do
            {int, ""} -> int
            _ -> raise "invalid integer for #{env_name}: #{inspect(value)}"
          end
      end
    end

    repo_url =
      cond do
        database_url ->
          database_url

        cnpg_host ->
          "ecto://#{URI.encode_www_form(cnpg_username)}:#{URI.encode_www_form(cnpg_password)}@#{cnpg_host}:#{cnpg_port}/#{cnpg_database}"

        true ->
          raise """
          environment variable DATABASE_URL is missing.
          For example: ecto://USER:PASS@HOST/DATABASE
          """
      end

    pool_size = Env.integer("POOL_SIZE", 10)
    search_path = System.get_env("CNPG_SEARCH_PATH", "platform, public")

    database_timeout = parse_optional_int_env.("DATABASE_TIMEOUT_MS")
    database_pool_timeout = parse_optional_int_env.("DATABASE_POOL_TIMEOUT_MS")
    queue_target = parse_optional_int_env.("DATABASE_QUEUE_TARGET_MS")
    queue_interval = parse_optional_int_env.("DATABASE_QUEUE_INTERVAL_MS")

    database_prepare =
      case System.get_env("DATABASE_PREPARE", "") do
        "unnamed" -> :unnamed
        "named" -> :named
        _ -> nil
      end

    repo_opts =
      [
        url: repo_url,
        ssl: if(cnpg_ssl_enabled, do: cnpg_ssl_opts, else: false),
        pool_size: pool_size,
        socket_options: maybe_ipv6,
        parameters: [search_path: search_path],
        types: ServiceRadar.PostgresTypes
      ]
      |> then(fn opts ->
        if queue_target, do: Keyword.put(opts, :queue_target, queue_target), else: opts
      end)
      |> then(fn opts ->
        if queue_interval, do: Keyword.put(opts, :queue_interval, queue_interval), else: opts
      end)
      |> then(fn opts ->
        if database_timeout, do: Keyword.put(opts, :timeout, database_timeout), else: opts
      end)
      |> then(fn opts ->
        if database_pool_timeout,
          do: Keyword.put(opts, :pool_timeout, database_pool_timeout),
          else: opts
      end)
      |> then(fn opts ->
        if database_prepare, do: Keyword.put(opts, :prepare, database_prepare), else: opts
      end)

    control_repo_pool_size = Env.integer("CONTROL_REPO_POOL_SIZE", 5)

    control_repo_queue_target =
      parse_optional_int_env.("CONTROL_DATABASE_QUEUE_TARGET_MS") || queue_target

    control_repo_queue_interval =
      parse_optional_int_env.("CONTROL_DATABASE_QUEUE_INTERVAL_MS") || queue_interval

    control_repo_timeout =
      parse_optional_int_env.("CONTROL_DATABASE_TIMEOUT_MS") || database_timeout

    control_repo_pool_timeout =
      parse_optional_int_env.("CONTROL_DATABASE_POOL_TIMEOUT_MS") || database_pool_timeout

    control_repo_opts =
      repo_opts
      |> Keyword.put(:pool_size, control_repo_pool_size)
      |> then(fn opts ->
        if control_repo_queue_target,
          do: Keyword.put(opts, :queue_target, control_repo_queue_target),
          else: opts
      end)
      |> then(fn opts ->
        if control_repo_queue_interval,
          do: Keyword.put(opts, :queue_interval, control_repo_queue_interval),
          else: opts
      end)
      |> then(fn opts ->
        if control_repo_timeout, do: Keyword.put(opts, :timeout, control_repo_timeout), else: opts
      end)
      |> then(fn opts ->
        if control_repo_pool_timeout,
          do: Keyword.put(opts, :pool_timeout, control_repo_pool_timeout),
          else: opts
      end)

    config :serviceradar_core, ServiceRadar.ControlRepo, control_repo_opts

    config :serviceradar_core, ServiceRadar.Repo, repo_opts

    config :serviceradar_core, :platform_sync_component_id, platform_sync_component_id
  end
end
