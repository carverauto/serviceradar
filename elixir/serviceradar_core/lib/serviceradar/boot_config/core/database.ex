defmodule ServiceRadar.BootConfig.Core.Database do
  @moduledoc false

  import Config

  alias ServiceRadar.BootConfig.Env

  def configure do
    netflow_security_refresh_reschedule_seconds =
      "NETFLOW_SECURITY_REFRESH_INTERVAL_SECONDS"
      |> System.get_env()
      |> case do
        nil -> 86_400
        "" -> 86_400
        _ -> max(Env.integer("NETFLOW_SECURITY_REFRESH_INTERVAL_SECONDS", 86_400), 86_400)
      end

    netflow_security_refresh_cache_ttl_seconds =
      "NETFLOW_SECURITY_REFRESH_CACHE_TTL_SECONDS"
      |> System.get_env()
      |> case do
        nil ->
          netflow_security_refresh_reschedule_seconds

        "" ->
          netflow_security_refresh_reschedule_seconds

        _ ->
          Env.integer(
            "NETFLOW_SECURITY_REFRESH_CACHE_TTL_SECONDS",
            netflow_security_refresh_reschedule_seconds
          )
      end

    database_url =
      System.get_env("DATABASE_URL") ||
        raise """
        environment variable DATABASE_URL is missing.
        For example: ecto://USER:PASS@HOST/DATABASE
        """

    maybe_ipv6 = if System.get_env("ECTO_IPV6") in ~w(true 1), do: [:inet6], else: []
    ssl_mode = System.get_env("CNPG_SSL_MODE", "require")

    ssl_opts =
      case ssl_mode do
        "disable" -> false
        _ -> [verify: :verify_none]
      end

    pool_size = Env.parse_integer(System.get_env("POOL_SIZE") || "10") || 10
    search_path = System.get_env("CNPG_SEARCH_PATH", "platform, public")

    database_timeout =
      "DATABASE_TIMEOUT_MS"
      |> System.get_env()
      |> case do
        nil -> nil
        "" -> nil
        value -> Env.parse_integer(value)
      end

    database_pool_timeout =
      "DATABASE_POOL_TIMEOUT_MS"
      |> System.get_env()
      |> case do
        nil -> nil
        "" -> nil
        value -> Env.parse_integer(value)
      end

    database_prepare =
      case System.get_env("DATABASE_PREPARE", "") do
        "unnamed" -> :unnamed
        "named" -> :named
        _ -> nil
      end

    repo_opts = [
      url: database_url,
      ssl: ssl_opts,
      socket_options: maybe_ipv6,
      pool_size: pool_size,
      parameters: [search_path: search_path],
      types: ServiceRadar.PostgresTypes
    ]

    queue_target =
      "DATABASE_QUEUE_TARGET_MS"
      |> System.get_env()
      |> case do
        nil -> nil
        "" -> nil
        value -> Env.parse_integer(value)
      end

    queue_interval =
      "DATABASE_QUEUE_INTERVAL_MS"
      |> System.get_env()
      |> case do
        nil -> nil
        "" -> nil
        value -> Env.parse_integer(value)
      end

    repo_opts =
      repo_opts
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

    control_repo_pool_size =
      Env.parse_integer(System.get_env("CONTROL_REPO_POOL_SIZE") || "5") || 5

    control_repo_queue_target =
      "CONTROL_DATABASE_QUEUE_TARGET_MS"
      |> System.get_env()
      |> case do
        nil -> queue_target
        "" -> nil
        value -> Env.parse_integer(value)
      end

    control_repo_queue_interval =
      "CONTROL_DATABASE_QUEUE_INTERVAL_MS"
      |> System.get_env()
      |> case do
        nil -> queue_interval
        "" -> nil
        value -> Env.parse_integer(value)
      end

    control_repo_timeout =
      "CONTROL_DATABASE_TIMEOUT_MS"
      |> System.get_env()
      |> case do
        nil -> database_timeout
        "" -> nil
        value -> Env.parse_integer(value)
      end

    control_repo_pool_timeout =
      "CONTROL_DATABASE_POOL_TIMEOUT_MS"
      |> System.get_env()
      |> case do
        nil -> database_pool_timeout
        "" -> nil
        value -> Env.parse_integer(value)
      end

    # Ecto logs every statement, and repo_opts above sets no :log key, so it defaults to logging
    # each one. In the integration suite that produced ~40MB of begin/commit/advisory-lock/SELECT
    # noise in a single run -- 4842 "begin" lines alone -- burying the four real failures at line
    # 239878 of a 239911-line log.
    #
    # This belongs here rather than in config/test.exs for two reasons. Runtime config is applied
    # last and replaces the ServiceRadar.Repo config wholesale, so a :log key set in test.exs is
    # discarded. And placing it before control_repo_opts is derived below means ControlRepo
    # inherits it too, rather than needing a second copy.
    #
    # Ecto's :log is the level queries are logged AT, not a threshold, so `false` is the only way
    # to silence them. Failing queries still surface through the exceptions they raise.
    repo_opts =
      if config_env() == :test do
        Keyword.put(repo_opts, :log, false)
      else
        repo_opts
      end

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

    config :serviceradar_core, ServiceRadar.Observability.NetflowSecurityRefreshWorker,
      reschedule_seconds: netflow_security_refresh_reschedule_seconds,
      cache_ttl_seconds: netflow_security_refresh_cache_ttl_seconds

    config :serviceradar_core, ServiceRadar.Repo, repo_opts
  end
end
