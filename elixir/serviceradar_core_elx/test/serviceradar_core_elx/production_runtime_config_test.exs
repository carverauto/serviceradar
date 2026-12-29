defmodule ServiceRadarCoreElx.ProductionRuntimeConfigTest do
  use ServiceRadarCoreElx.ProductionConfigCase, async: false

  alias ServiceRadar.Analytics.StarRocks
  alias ServiceRadar.Edge.AgentCommandCleanupWorker
  alias ServiceRadar.Jobs.RootSpanRatioWorker
  alias ServiceRadar.Jobs.SecurityEventsRetentionWorker
  alias ServiceRadar.NetworkDiscovery.TopologyGraph
  alias ServiceRadar.Observability.ApiEventsRetentionWorker
  alias ServiceRadar.Observability.CapacityForecasting.Worker
  alias ServiceRadar.Security.AuditVersionRetentionWorker

  @base_config Path.expand("../../config/config.exs", __DIR__)
  @prod_config Path.expand("../../config/prod.exs", __DIR__)
  @core_runtime_config Path.expand("../../../serviceradar_core/config/runtime.exs", __DIR__)

  test "prod config uses the shipped Req client for Swoosh API adapters" do
    swoosh_config = Config.Reader.read!(@prod_config, env: :prod)[:swoosh]

    assert swoosh_config[:api_client] == Swoosh.ApiClient.Req
    assert Code.ensure_loaded?(Req)
    refute Code.ensure_loaded?(:hackney)
  end

  test "local mailer runtime retains the production Req API client" do
    with_env("SERVICERADAR_LOCAL_MAILER", "true")

    swoosh_config =
      @prod_config
      |> Config.Reader.read!(env: :prod)
      |> Config.Reader.merge(read_prod_config())
      |> Keyword.fetch!(:swoosh)

    assert swoosh_config[:api_client] == Swoosh.ApiClient.Req
    assert swoosh_config[:local] == true
  end

  # The deployed image evaluates only this tree's runtime.exs, so the Helm
  # mailer environment reaching serviceradar_core's runtime.exs proves nothing
  # about production. These three assert the whole chain: Helm sets
  # SMTP_RELAY_*, this runtime.exs turns it into a mailer, and an unconfigured
  # deployment is left in the state OutboundMail.diagnose/0 refuses rather than
  # one that reports every send as successful.
  test "prod config builds an SMTP mailer from the Helm relay environment" do
    with_env("SMTP_RELAY_HOST", "smtp.example.com")
    with_env("SMTP_RELAY_PORT", "2525")
    with_env("SMTP_RELAY_USERNAME", "serviceradar")
    with_env("SMTP_RELAY_PASSWORD", "relay-password")

    mailer = read_prod_config()[:serviceradar_core][ServiceRadar.Mailer]

    assert mailer[:adapter] == Swoosh.Adapters.SMTP
    assert mailer[:relay] == "smtp.example.com"
    assert mailer[:port] == 2525
    assert mailer[:username] == "serviceradar"
    assert :ok = ServiceRadar.OutboundMail.diagnose(mailer)
  end

  test "prod config leaves an unconfigured deployment in a state that fails validation" do
    with_env("SMTP_RELAY_HOST", nil)
    with_env("SERVICERADAR_MAILER_ADAPTER", nil)
    with_env("SERVICERADAR_LOCAL_MAILER", nil)

    mailer = read_prod_config()[:serviceradar_core][ServiceRadar.Mailer]

    assert mailer[:adapter] == Swoosh.Adapters.Test

    assert {:error, {:non_delivering_adapter, message}} =
             ServiceRadar.OutboundMail.diagnose(mailer)

    assert message =~ "Swoosh.Adapters.Test"
    assert message =~ "delivers nothing"
    assert message =~ "set Adapter to SMTP"
  end

  test "prod config selects the local mailbox when SERVICERADAR_LOCAL_MAILER is set" do
    with_env("SERVICERADAR_LOCAL_MAILER", "true")

    mailer = read_prod_config()[:serviceradar_core][ServiceRadar.Mailer]

    assert mailer[:adapter] == Swoosh.Adapters.Local
  end

  test "prod config carries the seasonal disposition worker options" do
    opts =
      read_prod_config()[:serviceradar_core][
        ServiceRadar.Observability.SeasonalDisposition.Worker
      ]

    assert opts[:enabled] == true
    assert opts[:emit_verdicts?] == true
    assert opts[:seasonal_n_sigma] == 3.0
    assert opts[:min_bucket_samples] == 4
    assert opts[:confirm_slots] == 2
  end

  test "prod config parses capacity forecasting source opt-ins from env" do
    with_env("SERVICERADAR_CAPACITY_FORECASTING_SOURCE_OPT_INS", " cpu_usage, interface_rate ,")

    opts =
      read_prod_config()[:serviceradar_core][Worker]

    assert opts[:default_source_opt_ins] == ["cpu_usage", "interface_rate"]
  end

  test "prod config defaults capacity forecasting source opt-ins to empty" do
    with_env("SERVICERADAR_CAPACITY_FORECASTING_SOURCE_OPT_INS", nil)

    opts =
      read_prod_config()[:serviceradar_core][Worker]

    assert opts[:default_source_opt_ins] == []
  end

  # Core mints the plugin download URLs embedded in agent configs. An agent that
  # cannot reach the operator-facing URL (an on-prem load balancer without
  # hairpin NAT) must be handed the agent-facing one instead.
  test "prod config mints agent plugin downloads from AGENT_PLUGIN_STORAGE_PUBLIC_URL" do
    with_env("PLUGIN_STORAGE_PUBLIC_URL", "https://serviceradar.example.com")
    with_env("AGENT_PLUGIN_STORAGE_PUBLIC_URL", " https://agent-gateway.example.internal:50053 ")

    plugin_storage = read_prod_config()[:serviceradar_core][:plugin_storage]

    assert plugin_storage[:public_url] == "https://agent-gateway.example.internal:50053"
  end

  test "prod config falls back to PLUGIN_STORAGE_PUBLIC_URL for agent plugin downloads" do
    with_env("PLUGIN_STORAGE_PUBLIC_URL", "https://serviceradar.example.com")
    with_env("AGENT_PLUGIN_STORAGE_PUBLIC_URL", "")

    plugin_storage = read_prod_config()[:serviceradar_core][:plugin_storage]

    assert plugin_storage[:public_url] == "https://serviceradar.example.com"
  end

  # Module-scoped blocks are the drift this file was written to catch, but the
  # original guard only covered the Oban crontab. These four are defined in
  # elixir/serviceradar_core/config/runtime.exs; a release evaluates ONLY its own
  # runtime.exs, so each has to be mirrored in this tree or its env vars are
  # silently inert in production -- Application.get_env/3 falls through to the
  # compiled default and nothing logs. Confirmed 2026-08-27 by RPC against the
  # deployed demo node, where the TopologyGraph block read back nil.
  #
  # Blocks deliberately absent because nothing in this release reaches them:
  # RemoteAccessSSHCACommandSigner and ServiceRadar.Edge.RemoteAccessSSHCertificates.
  @mirrored_core_config_blocks [
    AgentCommandCleanupWorker,
    RootSpanRatioWorker,
    SecurityEventsRetentionWorker,
    ApiEventsRetentionWorker,
    AuditVersionRetentionWorker,
    TopologyGraph,
    ServiceRadar.Observability.ThreatIntelRawPayloadStore,
    ServiceRadar.WorkloadIdentity,
    ServiceRadar.Inventory.ExposureTransitionRelay,
    ServiceRadar.Inventory.ExposureDimensionRelay,
    StarRocks
  ]

  @topology_graph TopologyGraph

  test "prod config mirrors every serviceradar_core module block the release reads" do
    config = read_prod_config()[:serviceradar_core]

    for module <- @mirrored_core_config_blocks do
      assert Keyword.keyword?(config[module]),
             "config :serviceradar_core, #{inspect(module)} is missing from this release's " <>
               "runtime.exs, so its env vars are inert in production"
    end
  end

  # The list above is kept by hand, so a key nobody adds to it is not checked.
  # This compares the two files directly: every key core's runtime.exs sets
  # under :serviceradar_core must be set here too. Plain keys count as well as
  # module blocks. A key core sets only inside a branch the stubbed environment
  # does not take is not visible here; the list above covers those.

  # This release sets the key, but in a branch the stubbed environment skips.
  @set_conditionally_here [ServiceRadar.NATS.Connection]

  test "prod config sets every serviceradar_core key that core's runtime.exs sets" do
    core_keys =
      @core_runtime_config
      |> Config.Reader.read!(env: :prod)
      |> Keyword.get(:serviceradar_core, [])
      |> Keyword.keys()

    release_keys = Keyword.keys(read_prod_config()[:serviceradar_core])
    missing = core_keys -- (release_keys ++ @set_conditionally_here)

    assert core_keys != [],
           "core's runtime.exs set no :serviceradar_core keys; nothing was compared"

    assert missing == [],
           "set in serviceradar_core/config/runtime.exs but not in this release's " <>
             "runtime.exs, so their env vars are inert in production: #{inspect(missing)}"
  end

  test "prod config applies the Helm-rendered Ansible, add-on and prefix-tag settings" do
    with_env("ANSIBLE_CATALOG_BASE_DIR", "/var/lib/serviceradar/ansible_catalog")
    with_env("ANSIBLE_RETENTION_RUN_DETAIL_DAYS", "14")
    with_env("ANSIBLE_RETENTION_RUN_SUMMARY_DAYS", "")
    with_env("AWX_RUN_WATCHDOG_INTERVAL_SECONDS", "5")

    with_env(
      "SERVICERADAR_ENDPOINT_INVENTORY_ADDON_ARTIFACTS",
      ~s({"linux/amd64":"registry.example.com/addon@sha256:abc"})
    )

    with_env("SERVICERADAR_ENDPOINT_INVENTORY_ADDON_OCI_REF", "registry.example.com/addon:1.2.3")
    with_env("SERVICERADAR_PREFIX_TAG_ENRICHMENT_ENABLED", "true")
    with_env("SERVICERADAR_REMOTE_ACCESS_DESKTOP_RDP_ENABLED", "true")

    core_config = read_prod_config()[:serviceradar_core]

    assert core_config[:ansible_catalog_base_dir] == "/var/lib/serviceradar/ansible_catalog"
    assert core_config[:ansible_retention_run_detail_days] == 14
    # Helm renders an empty string for "keep run summaries forever".
    assert core_config[:ansible_retention_run_summary_days] == nil
    # Below the 30-second floor the watchdog would hammer the controller.
    assert core_config[:awx_run_watchdog_interval_seconds] == 30
    assert core_config[:prefix_tag_enrichment_enabled] == true
    assert core_config[:remote_access_desktop_rdp_enabled] == true

    assert Enum.sort(core_config[:endpoint_inventory_native_addon_package]) == [
             artifacts: %{"linux/amd64" => "registry.example.com/addon@sha256:abc"},
             source_oci_ref: "registry.example.com/addon:1.2.3"
           ]

    # An add-on with nothing configured stays staged: no artifacts, no pins.
    assert core_config[:netprobe_native_addon_package] == [artifacts: %{}]
  end

  test "prod config computes no temp-directory default for the Ansible catalog" do
    # The migrations Job evaluates this file with a read-only root filesystem and
    # no /tmp, and does not set this variable. A default built from
    # System.tmp_dir!/0 here raised and failed every upgrade's migrations.
    with_env("ANSIBLE_CATALOG_BASE_DIR", nil)

    assert read_prod_config()[:serviceradar_core][:ansible_catalog_base_dir] == nil
  end

  test "prod config enables automated MTR by default" do
    core_config = read_prod_config()[:serviceradar_core]

    # Asserted here rather than in serviceradar_core because only this tree is
    # evaluated by the release; core's copy of these keys is inert in production.
    assert core_config[:mtr_automation_enabled] == true
    assert core_config[:mtr_automation_baseline_enabled] == true
    assert core_config[:mtr_automation_trigger_enabled] == true
    assert core_config[:mtr_automation_consensus_enabled] == true
  end

  test "prod config lets MTR_AUTOMATION_ENABLED seed the unset stage flags" do
    with_env("MTR_AUTOMATION_ENABLED", "false")

    core_config = read_prod_config()[:serviceradar_core]

    # `enabled` gates no worker itself -- it is the fallback each stage flag
    # inherits, which is why the chart renders all four.
    assert core_config[:mtr_automation_enabled] == false
    assert core_config[:mtr_automation_baseline_enabled] == false
    assert core_config[:mtr_automation_trigger_enabled] == false
    assert core_config[:mtr_automation_consensus_enabled] == false
  end

  test "prod config honours a per-stage MTR opt-out over the master value" do
    with_env("MTR_AUTOMATION_CONSENSUS_ENABLED", "false")

    core_config = read_prod_config()[:serviceradar_core]

    assert core_config[:mtr_automation_consensus_enabled] == false
    assert core_config[:mtr_automation_baseline_enabled] == true
    assert core_config[:mtr_automation_trigger_enabled] == true
  end

  test "prod config enables StarRocks from Helm env" do
    with_env("SERVICERADAR_STARROCKS_ENABLED", "true")
    with_env("SERVICERADAR_STARROCKS_CATALOG_ENABLED", "true")
    with_env("SERVICERADAR_STARROCKS_FE_HTTP", "http://lab-fe-service.starrocks.svc:8030")
    with_env("SERVICERADAR_STARROCKS_FE_HOST", "lab-fe-service.starrocks.svc")
    with_env("SERVICERADAR_STARROCKS_FE_QUERY_PORT", "9030")
    with_env("SERVICERADAR_STARROCKS_DATABASE", "serviceradar")

    starrocks =
      read_prod_config()[:serviceradar_core][StarRocks]

    assert starrocks[:enabled] == true
    assert starrocks[:catalog_enabled] == true

    assert starrocks[:fe_http] == "http://lab-fe-service.starrocks.svc:8030"
    assert starrocks[:fe_mysql_host] == "lab-fe-service.starrocks.svc"
    assert starrocks[:fe_mysql_port] == 9030
    assert starrocks[:database] == "serviceradar"
  end

  test "prod config wires the egress CONNECT proxy for external downloads" do
    with_env("SERVICERADAR_EGRESS_PROXY", "http://proxy.example.com:8080")

    assert read_prod_config()[:serviceradar_core][:egress_proxy] == %{
             scheme: :http,
             host: "proxy.example.com",
             port: 8080
           }
  end

  test "prod config leaves the egress proxy unset when the deployment has none" do
    with_env("SERVICERADAR_EGRESS_PROXY", nil)

    assert read_prod_config()[:serviceradar_core][:egress_proxy] == nil
  end

  test "canonical prune guard override is reachable from the environment" do
    refute read_prod_config()[:serviceradar_core][@topology_graph][:canonical_prune_guard_override]

    with_env("SERVICERADAR_TOPOLOGY_CANONICAL_PRUNE_GUARD_OVERRIDE", "true")

    assert read_prod_config()[:serviceradar_core][@topology_graph][:canonical_prune_guard_override]
  end

  test "canonical prune max fraction is reachable from the environment" do
    topology = read_prod_config()[:serviceradar_core][@topology_graph]
    assert topology[:canonical_prune_max_fraction] == 0.5

    with_env("SERVICERADAR_TOPOLOGY_CANONICAL_PRUNE_MAX_PERCENT", "80")

    assert read_prod_config()[:serviceradar_core][@topology_graph][:canonical_prune_max_fraction] ==
             0.8
  end

  # Helm renders SYNC_INGESTOR_* for core. Only serviceradar_core's runtime.exs
  # read them, so in this release they were inert and the queue ran on its
  # compiled defaults whatever the chart said.
  describe "sync ingestor settings" do
    @sync_ingestor_env ~w(
      SYNC_INGESTOR_ASYNC
      SYNC_INGESTOR_BATCH_CONCURRENCY
      SYNC_INGESTOR_COALESCE_MS
      SYNC_INGESTOR_MAX_INFLIGHT
      SYNC_INGESTOR_QUEUE_MAX_CHUNKS
      SYNC_INGESTOR_WORKER_TIMEOUT_MS
    )

    test "prod config applies the chart defaults when the environment is unset" do
      Enum.each(@sync_ingestor_env, &with_env(&1, nil))

      config = read_prod_config()[:serviceradar_core]

      assert config[:sync_ingestor_async] == true
      assert config[:sync_ingestor_batch_concurrency] == 2
      assert config[:sync_ingestor_coalesce_ms] == 250
      assert config[:sync_ingestor_max_inflight] == 2
      assert config[:sync_ingestor_queue_max_chunks] == 10
      assert config[:sync_ingestor_worker_timeout_ms] == 120_000
    end

    test "each setting is reachable from the environment" do
      with_env("SYNC_INGESTOR_ASYNC", "false")
      with_env("SYNC_INGESTOR_BATCH_CONCURRENCY", "4")
      with_env("SYNC_INGESTOR_COALESCE_MS", "500")
      with_env("SYNC_INGESTOR_MAX_INFLIGHT", "3")
      with_env("SYNC_INGESTOR_QUEUE_MAX_CHUNKS", "20")
      with_env("SYNC_INGESTOR_WORKER_TIMEOUT_MS", "900000")

      config = read_prod_config()[:serviceradar_core]

      assert config[:sync_ingestor_async] == false
      assert config[:sync_ingestor_batch_concurrency] == 4
      assert config[:sync_ingestor_coalesce_ms] == 500
      assert config[:sync_ingestor_max_inflight] == 3
      assert config[:sync_ingestor_queue_max_chunks] == 20
      assert config[:sync_ingestor_worker_timeout_ms] == 900_000
    end

    test "a worker timeout that is not a positive integer falls back to the default" do
      for value <- ["0", "-5", "abc", ""] do
        with_env("SYNC_INGESTOR_WORKER_TIMEOUT_MS", value)

        assert read_prod_config()[:serviceradar_core][:sync_ingestor_worker_timeout_ms] ==
                 120_000,
               "SYNC_INGESTOR_WORKER_TIMEOUT_MS=#{inspect(value)}"
      end
    end
  end

  test "base config includes NetworkConfig and NetworkChanges in ash_domains" do
    config = Config.Reader.read!(@base_config, env: :prod)
    domains = config[:serviceradar_core][:ash_domains] || []
    assert ServiceRadar.NetworkConfig in domains
    assert ServiceRadar.NetworkChanges in domains
  end
end
