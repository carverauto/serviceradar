defmodule ServiceRadarWebNG.Application do
  # See https://hexdocs.pm/elixir/Application.html
  # for more information on OTP Applications
  @moduledoc false

  use Application

  alias Swoosh.Adapters.Local.Storage.Manager

  require Logger

  Module.register_attribute(__MODULE__, :sobelow_skip, accumulate: true)

  @impl true
  def start(_type, _args) do
    ServiceRadarWebNG.SRQLCatalogCache.init()
    ServiceRadarWebNG.ReleaseSourceCache.init()
    ServiceRadarWebNG.SettingsShellCache.init()

    # Auto-start distributed Erlang if not already running and cluster is enabled
    maybe_start_distribution()

    # Attach OTEL auto-instrumentation handlers (SDK configured in runtime.exs)
    ServiceRadar.Telemetry.OtelSetup.attach_instrumentations(
      instrumentations: [:phoenix, :ecto],
      ecto_repo: ServiceRadar.Repo
    )

    # Build children list, conditionally adding PubSub if not already running
    # (serviceradar_core may have already started these)
    base_children =
      [
        ServiceRadarWebNG.CertificatePolicyCache,
        ServiceRadarWebNG.HorizonProxy.Upstream,
        # Web telemetry
        ServiceRadarWebNG.Topology.WorldSupervisor,
        # Runtime topology link cache served to the dashboard and God View streams.
        ServiceRadarWebNG.Topology.RuntimeGraph,
        # Runtime index of package-shipped display and config contracts. Owns an
        # ETS table so a LiveView mount - including a disconnected one - resolves
        # a contract without querying.
        ServiceRadarWebNG.Observability.ContractRegistry
      ]
      |> Kernel.++(web_runtime().web_children())
      |> maybe_add_control_plane_runtime_listener()
      |> maybe_add_archive_storage_listener()
      |> maybe_add_nvr_publication_listener()
      |> maybe_add_collector_enrollment_listener()
      |> maybe_add_metrics_listener()
      |> maybe_add_grpc_supervisor()
      |> maybe_add_first_party_plugin_sync_scheduler()
      |> maybe_add_native_addon_sync_scheduler()
      |> maybe_add_cron_scheduler()
      |> maybe_add_first_party_dashboard_seeder()
      |> maybe_add_system_report_seeder()
      |> Kernel.++([
        # DNS cluster for Kubernetes deployments
        {DNSCluster, query: Application.get_env(:serviceradar_web_ng, :dns_cluster_query) || :ignore}
      ])
      |> maybe_add_local_mailer_storage()

    # Add PubSub instances only if not already running (avoid conflict with serviceradar_core)
    pubsub_children =
      []
      |> maybe_add_pubsub(ServiceRadar.PubSub)
      |> maybe_add_pubsub(ServiceRadarWebNG.PubSub)

    # Note: We don't start Phoenix.React here because the JDM editor uses
    # client-side rendering via LiveView hooks. The editor has complex browser
    # dependencies (ReactFlow, Monaco Editor) that don't work well with SSR.
    # If we add simpler React components that benefit from SSR, enable Phoenix.React here.
    # react_children = [Phoenix.React]

    # The per-pod MMDB fetch is not started here: ServiceRadar.Application in
    # serviceradar_core starts it in this VM. A second copy downloaded the same
    # files into the same directory at the same time.
    children =
      pubsub_children ++
        base_children ++
        [
          {Finch,
           name: ServiceRadarWebNG.HorizonFinch,
           pools: %{
             default: [
               conn_opts: [transport_opts: [timeout: 5_000]],
               conn_max_idle_time: 10_000,
               http2: [
                 ping_interval: 15_000,
                 max_connection_age: 300_000,
                 max_connection_age_jitter: 30_000
               ]
             ]
           }},
          ServiceRadarWebNG.Dashboards.FrameCache,
          ServiceRadarWebNG.Dashboards.MapTileOriginCache,
          ServiceRadarWebNG.CameraTimelineAdmission,
          {DynamicSupervisor, name: ServiceRadarWebNG.CameraPtz.Supervisor, strategy: :one_for_one},
          ServiceRadarWebNG.FieldSurveyStreamLimiter,
          {Task.Supervisor, name: ServiceRadarWebNG.TaskSupervisor},
          # After the task supervisor: its shutdown flush writes through it.
          ServiceRadarWebNG.ApiTokenUsage
        ]

    # Ensure ServiceRadar.Repo is started (may already be started by serviceradar_core)
    ensure_repo_started()

    # Bootstrap the default admin user if credentials are available.
    ServiceRadarWebNG.Bootstrap.AdminUser.ensure_admin_user()

    # Loudly surface the local-login break-glass switch when it is active.
    maybe_warn_break_glass()
    ServiceRadar.Plugins.StorageToken.warn_if_signing_secret_missing()

    # Check core-elx availability for cluster coordination
    check_core_elx_health()

    # See https://hexdocs.pm/elixir/Supervisor.html
    # for other strategies and supported options
    opts = [strategy: :one_for_one, name: ServiceRadarWebNG.Supervisor]
    Supervisor.start_link(children, opts)
  end

  # Tell Phoenix to update the endpoint configuration
  # whenever the application is updated.
  @impl true
  def config_change(changed, _new, removed) do
    web_runtime().config_change(changed, removed)
    :ok
  end

  defp maybe_warn_break_glass do
    auth = Application.get_env(:serviceradar_web_ng, :auth, [])

    if Keyword.get(auth, :force_local_login, false) == true do
      Logger.warning(
        "[break-glass] SERVICERADAR_AUTH_FORCE_LOCAL_LOGIN is ACTIVE: local password " <>
          "login is permitted for any account regardless of SSO enforcement. This is the " <>
          "break-glass recovery hatch — disable it once normal SSO access is restored."
      )
    end

    if Keyword.get(auth, :disable_sso, false) == true do
      Logger.warning("[auth] SERVICERADAR_AUTH_DISABLE_SSO is active: the SSO button is hidden.")
    end

    :ok
  end

  defp web_runtime do
    Module.concat(["ServiceRadarWebNG", "Web", "Runtime"])
  end

  defp maybe_add_local_mailer_storage(children) do
    if Application.get_env(:serviceradar_web_ng, :local_mailer, false) do
      case Process.whereis(Manager) do
        nil -> children ++ [Manager]
        _pid -> children
      end
    else
      children
    end
  end

  defp maybe_add_control_plane_runtime_listener(children) do
    config = Application.get_env(:serviceradar_web_ng, :control_plane_runtime, [])

    if ServiceRadarWebNG.ControlPlaneRuntimeAccess.enabled?() do
      port = Keyword.get(config, :port, 4001)

      listener =
        Supervisor.child_spec(
          {Bandit, plug: ServiceRadarWebNGWeb.ControlPlaneRuntimeRouter, scheme: :http, ip: {0, 0, 0, 0}, port: port},
          id: ServiceRadarWebNG.ControlPlaneRuntimeListener
        )

      children ++ [listener]
    else
      children
    end
  end

  defp maybe_add_archive_storage_listener(children) do
    config = Application.get_env(:serviceradar_web_ng, :archive_storage_listener, [])

    if Keyword.get(config, :enabled, false),
      do: children ++ [ServiceRadarWebNG.ArchiveStorageListener.child_spec(config)],
      else: children
  end

  defp maybe_add_nvr_publication_listener(children) do
    config = Application.get_env(:serviceradar_web_ng, :nvr_publication_listener, [])

    if Keyword.get(config, :enabled, false),
      do: children ++ [ServiceRadarWebNG.NVRPublicationListener.child_spec(config)],
      else: children
  end

  defp maybe_add_collector_enrollment_listener(children) do
    config = Application.get_env(:serviceradar_web_ng, :collector_enrollment_listener, [])

    if Keyword.get(config, :enabled, false),
      do: children ++ [ServiceRadarWebNG.CollectorEnrollmentListener.child_spec(config)],
      else: children
  end

  defp maybe_add_metrics_listener(children) do
    config = Application.get_env(:serviceradar_web_ng, :metrics_listener, [])

    if Keyword.get(config, :enabled, false) do
      port = Keyword.get(config, :port, 9090)

      listener =
        Supervisor.child_spec(
          {Bandit, plug: ServiceRadarWebNGWeb.MetricsRouter, scheme: :http, ip: {0, 0, 0, 0}, port: port},
          id: ServiceRadarWebNG.MetricsListener
        )

      children ++ [listener]
    else
      children
    end
  end

  defp maybe_add_grpc_supervisor(children) do
    # grpc 1.0 starts the GRPC.Client.Supervisor DynamicSupervisor automatically
    # via GRPC.Client.Application (mod: in grpc's mix.exs), which boots before this
    # app. No manual client-supervisor child is required (and GRPC.Client.Supervisor
    # is no longer a startable module in grpc 1.0).
    children
  end

  defp maybe_add_first_party_plugin_sync_scheduler(children) do
    # Started whenever seeders_enabled is true (always true in prod/dev; false in
    # config/test.exs so background ObanEnsureScheduled/version tasks do not run
    # against the SQL Sandbox). Workers gate on RuntimeFeatureSettingsRuntime.enabled?/1.
    if Application.get_env(:serviceradar_core, :seeders_enabled, true) do
      children ++
        [
          ServiceRadarWebNG.Plugins.FirstPartySyncScheduler,
          version_sync_task(
            :first_party_plugin_version_sync,
            ServiceRadarWebNG.Plugins.FirstPartySyncWorker
          )
        ]
    else
      children
    end
  end

  # A one-shot task that asks a sync worker to run if the release version changed. The
  # worker is named, not called, here: this module starts children of every context and
  # belongs to none of them.
  defp version_sync_task(id, worker) do
    %{
      id: id,
      start: {Task, :start_link, [worker, :enqueue_if_version_changed, []]},
      restart: :temporary
    }
  end

  defp maybe_add_native_addon_sync_scheduler(children) do
    # Started whenever seeders_enabled is true (always true in prod/dev; false in
    # config/test.exs so background ObanEnsureScheduled/version tasks do not run
    # against the SQL Sandbox). Workers gate on RuntimeFeatureSettingsRuntime.enabled?/1.
    if Application.get_env(:serviceradar_core, :seeders_enabled, true) do
      children ++
        [
          ServiceRadarWebNG.Plugins.NativeAddonSyncScheduler,
          version_sync_task(:native_addon_version_sync, ServiceRadarWebNG.Plugins.NativeAddonSyncWorker)
        ]
    else
      children
    end
  end

  defp maybe_add_cron_scheduler(children) do
    if Application.get_env(:serviceradar_core, :seeders_enabled, true) do
      children ++ ServiceRadarWebNG.Jobs.CronScheduler.children()
    else
      children
    end
  end

  defp maybe_add_first_party_dashboard_seeder(children) do
    if Application.get_env(:serviceradar_core, :seeders_enabled, true) do
      children ++ [ServiceRadarWebNG.Dashboards.FirstPartyPackages]
    else
      children
    end
  end

  defp maybe_add_system_report_seeder(children) do
    if Application.get_env(:serviceradar_core, :seeders_enabled, true) do
      children ++ [ServiceRadarWebNG.Dashboards.SystemReports]
    else
      children
    end
  end

  # Auto-start distributed Erlang for cluster connectivity
  defp maybe_start_distribution do
    cluster_enabled? = System.get_env("CLUSTER_ENABLED", "false") == "true"
    tls_dist? = System.get_env("ENABLE_TLS_DIST", "false") == "true"

    case {Node.alive?(), cluster_enabled?, tls_dist?} do
      {true, _, _} ->
        Logger.info("Node already distributed: #{Node.self()}")
        maybe_connect_to_cluster()
        :ok

      {false, false, _} ->
        Logger.debug("Cluster not enabled, running as standalone node")
        :ok

      {false, true, true} ->
        # TLS distribution must be configured at VM startup via:
        # elixir --erl "-proto_dist inet_tls -ssl_dist_optfile /path/to/ssl_dist.conf"
        Logger.warning(
          "CLUSTER_ENABLED=true but ENABLE_TLS_DIST=true and node not distributed. " <>
            "Use ./dev-cluster.sh to start with TLS distribution."
        )

        :ok

      {false, true, false} ->
        start_distribution()
    end
  end

  defp start_distribution do
    ip = detect_ip_address()
    node_name = local_node_name(ip)
    cookie = release_cookie()

    Logger.info("Starting distributed Erlang as #{node_name}")

    # Start EPMD if not running
    case System.cmd("epmd", ["-daemon"], stderr_to_stdout: true) do
      {_, 0} -> :ok
      # Already running
      {_, 1} -> :ok
      {output, code} -> Logger.warning("EPMD start returned #{code}: #{output}")
    end

    # Small delay for EPMD to be ready
    Process.sleep(100)

    case Node.start(node_name, name_domain: :longnames) do
      {:ok, _pid} ->
        Node.set_cookie(cookie)
        Logger.info("Node started successfully as #{Node.self()} with cookie")
        maybe_connect_to_cluster()
        :ok

      {:error, reason} ->
        Logger.error("Failed to start distributed node: #{inspect(reason)}")
        :error
    end
  end

  defp detect_ip_address do
    # Try multiple methods to detect the appropriate IP
    with :error <- get_env_ip(),
         :error <- get_docker_gateway_ip(),
         :error <- get_default_interface_ip() do
      Logger.warning("Could not detect IP, falling back to 127.0.0.1")
      "127.0.0.1"
    end
  end

  defp get_env_ip do
    case System.get_env("NODE_IP") do
      nil -> :error
      ip -> ip
    end
  end

  defp get_docker_gateway_ip do
    # Try to get the docker network gateway IP
    network = System.get_env("DOCKER_NETWORK", "serviceradar_serviceradar-net")

    case System.find_executable("docker") do
      nil ->
        :error

      _ ->
        case System.cmd(
               "docker",
               [
                 "network",
                 "inspect",
                 network,
                 "--format",
                 "{{range .IPAM.Config}}{{.Gateway}}{{end}}"
               ],
               stderr_to_stdout: true
             ) do
          {ip, 0} when ip != "" ->
            String.trim(ip)

          _ ->
            :error
        end
    end
  rescue
    _ -> :error
  end

  defp get_default_interface_ip do
    # Get IP from hostname or default interface
    case :inet.getif() do
      {:ok, interfaces} ->
        # Find first non-loopback interface
        interfaces
        |> Enum.find(fn {{a, _, _, _}, _, _} -> a != 127 end)
        |> case do
          {{a, b, c, d}, _, _} -> "#{a}.#{b}.#{c}.#{d}"
          nil -> :error
        end

      _ ->
        :error
    end
  end

  defp maybe_connect_to_cluster do
    # Try to connect to known cluster hosts
    hosts = System.get_env("CLUSTER_HOSTS", "")

    if hosts != "" do
      hosts
      |> String.split(",")
      |> Enum.each(&try_connect_to_node/1)
    end
  end

  defp try_connect_to_node(host) do
    case remote_node(host) do
      {:ok, node} ->
        Logger.debug("Attempting to connect to #{node}")

        case Node.connect(node) do
          true -> Logger.info("Connected to #{node}")
          false -> Logger.debug("Could not connect to #{node} (may not be up yet)")
          :ignored -> Logger.debug("Connection to #{node} ignored")
        end

      :error ->
        Logger.warning("Skipping invalid cluster host entry: #{inspect(host)}")
    end
  end

  @sobelow_skip ["DOS.StringToAtom", "DOS.BinToAtom"]
  defp local_node_name(ip) do
    validated_ip =
      ip
      |> to_string()
      |> String.trim()
      |> case do
        ip when ip != "" ->
          if Regex.match?(~r/\A[0-9a-zA-Z:.%-]+\z/, ip), do: ip, else: "127.0.0.1"

        _ ->
          "127.0.0.1"
      end

    :"serviceradar_web_ng@#{validated_ip}"
  end

  @sobelow_skip ["DOS.StringToAtom"]
  defp release_cookie do
    cookie = "RELEASE_COOKIE" |> System.get_env("serviceradar_dev_cookie") |> String.trim()

    if cookie != "" and Regex.match?(~r/\A[0-9A-Za-z_.@-]{1,255}\z/, cookie) do
      String.to_atom(cookie)
    else
      :serviceradar_dev_cookie
    end
  end

  @sobelow_skip ["DOS.StringToAtom"]
  defp remote_node(host) do
    host = host |> to_string() |> String.trim()

    if Regex.match?(~r/\A[0-9A-Za-z_]+@[0-9A-Za-z_.:-]+\z/, host) do
      {:ok, String.to_atom(host)}
    else
      :error
    end
  end

  # Ensure the database Repo is started
  # This is a safety net in case serviceradar_core didn't start it
  defp ensure_repo_started do
    case GenServer.whereis(ServiceRadar.Repo) do
      pid when is_pid(pid) ->
        Logger.debug("ServiceRadar.Repo already started (pid: #{inspect(pid)})")
        :ok

      nil ->
        Logger.info("Starting ServiceRadar.Repo from web-ng application")

        case ServiceRadar.Repo.start_link([]) do
          {:ok, pid} ->
            Logger.info("ServiceRadar.Repo started successfully (pid: #{inspect(pid)})")
            :ok

          {:error, {:already_started, pid}} ->
            Logger.debug("ServiceRadar.Repo already started (pid: #{inspect(pid)})")
            :ok

          {:error, reason} ->
            Logger.error("Failed to start ServiceRadar.Repo: #{inspect(reason)}")
            :error
        end
    end
  end

  # Check if core-elx (cluster coordinator) is available
  # web-ng depends on core-elx for cluster coordination (ClusterSupervisor/ClusterHealth)
  # This is a non-blocking check - web-ng can still function without core-elx
  defp check_core_elx_health do
    cluster_enabled? = System.get_env("CLUSTER_ENABLED", "false") == "true"

    if cluster_enabled? do
      # Give the cluster a moment to form
      Task.start(fn ->
        # Wait a bit for cluster connections to establish
        Process.sleep(2000)
        do_core_elx_health_check()
      end)

      :ok
    else
      Logger.debug("Cluster not enabled, skipping core-elx health check")
      :ok
    end
  end

  defp do_core_elx_health_check do
    case ServiceRadar.Cluster.ClusterStatus.find_coordinator() do
      nil ->
        Logger.warning("""
        [web-ng] No core-elx coordinator found in cluster.

        web-ng can still function but cluster status will show limited information.
        Ensure core-elx is running with cluster_coordinator: true.

        Connected nodes: #{inspect(Node.list())}
        """)

        :no_coordinator

      coordinator_node ->
        Logger.info("[web-ng] Found core-elx coordinator: #{coordinator_node}")
        :ok
    end
  rescue
    e ->
      Logger.warning("[web-ng] Error checking core-elx health: #{inspect(e)}")
      :error
  end

  # Conditionally add PubSub to children list if not already running
  # This avoids conflicts when serviceradar_core has already started the PubSub
  defp maybe_add_pubsub(children, pubsub_name) do
    case Process.whereis(pubsub_name) do
      nil ->
        Logger.debug("Starting #{inspect(pubsub_name)} - not already running")
        child_spec = Supervisor.child_spec({Phoenix.PubSub, name: pubsub_name}, id: pubsub_name)
        children ++ [child_spec]

      pid when is_pid(pid) ->
        Logger.debug("#{inspect(pubsub_name)} already running at #{inspect(pid)}, skipping")
        children
    end
  end
end
