defmodule ServiceRadar.BootConfig.Release.Ingestion do
  @moduledoc false

  import Config

  alias ServiceRadar.Audit.AuditEventRelay
  alias ServiceRadar.BootConfig.Env
  alias ServiceRadar.Camera.RecordingEventRelay
  alias ServiceRadar.Edge.AddonRecordsStream
  alias ServiceRadar.Inventory.ExposureDimensionRelay
  alias ServiceRadar.Inventory.ExposureTransitionRelay
  alias ServiceRadar.NATS.StateBucketSizing
  alias ServiceRadar.Notifications.StreamPublisher
  alias ServiceRadar.Observability.ThreatIntelRawPayloadStore
  alias ServiceRadar.Observability.Zen.RuleBucket
  alias ServiceRadarCoreElx.CameraRelay.MediaPorts

  def configure do
    # Raw threat-intel payload object store. TTL 0 and max bucket size nil are both
    # "unbounded", so these are the only knobs bounding bucket growth.
    otx_raw_storage =
      case System.get_env("SERVICERADAR_OTX_RAW_STORAGE", "file") do
        "memory" -> :memory
        _ -> :file
      end

    # Automated MTR, mirrored from elixir/serviceradar_core/config/runtime.exs.
    # A release evaluates ONLY this file (see the block note above), so core's copy
    # never reaches production -- without this block every MTR_AUTOMATION_* variable
    # the chart and docker-compose render is inert on a release install and
    # CoordinatorChildren falls through to the compiled false.
    #
    # `MTR_AUTOMATION_ENABLED` is NOT a master switch: it is the value the three
    # stage flags inherit when their own variable is unset, and each worker is gated
    # on its own flag. Automation is on by default (#4542); set a stage variable, or
    # all four, to false to narrow or disable it.
    mtr_automation_enabled = System.get_env("MTR_AUTOMATION_ENABLED", "true") in ~w(true 1 yes)

    mtr_stage_enabled = fn env_name ->
      case System.get_env(env_name) do
        nil -> mtr_automation_enabled
        value -> value in ~w(true 1 yes)
      end
    end

    root_span_ratio_threshold =
      case Float.parse(System.get_env("SERVICERADAR_ROOT_SPAN_RATIO_THRESHOLD") || "") do
        {value, ""} when value > 0.0 and value <= 1.0 -> value
        _ -> 0.85
      end

    # ADDON_RECORDS, the core-owned stream of records native add-ons relay (a discard-old buffer
    # the coordinator creates or reconciles at start; its max_age is a fixed 7 days). Unset or
    # blank means 1 GiB / R3; an invalid size or replica count fails boot naming the variable.
    config :serviceradar_core, AddonRecordsStream,
      max_bytes:
        StateBucketSizing.bytes_from_env!(
          "SERVICERADAR_JS_ADDON_RECORDS_MAX_BYTES",
          AddonRecordsStream.default_max_bytes()
        ),
      replicas:
        StateBucketSizing.replicas_from_env!(
          "SERVICERADAR_JS_ADDON_RECORDS_REPLICAS",
          AddonRecordsStream.default_replicas()
        )

    config :serviceradar_core, AuditEventRelay,
      enabled: System.get_env("SERVICERADAR_AUDIT_EVENTS_ENABLED", "false") == "true",
      sources: AuditEventRelay.sources_from_env(),
      max_bytes:
        StateBucketSizing.bytes_from_env!(
          "SERVICERADAR_JS_AUDIT_CHANGE_EVENTS_MAX_BYTES",
          67_108_864
        ),
      replicas:
        StateBucketSizing.replicas_from_env!(
          "SERVICERADAR_JS_AUDIT_CHANGE_EVENTS_REPLICAS",
          1
        ),
      max_age_seconds: AuditEventRelay.max_age_seconds_from_env!()

    config :serviceradar_core, ExposureDimensionRelay,
      max_bytes:
        StateBucketSizing.bytes_from_env!(
          "SERVICERADAR_JS_EXPOSURE_DIMENSIONS_MAX_BYTES",
          ExposureDimensionRelay.default_max_bytes()
        )

    # Exposure transition stream size (EXPOSURE_TRANSITIONS, reconciled when the
    # relay starts). Unset or blank means 1 GiB; an invalid value fails boot.
    config :serviceradar_core, ExposureTransitionRelay,
      max_bytes:
        StateBucketSizing.bytes_from_env!(
          "SERVICERADAR_JS_EXPOSURE_TRANSITIONS_MAX_BYTES",
          ExposureTransitionRelay.default_max_bytes()
        )

    config :serviceradar_core, RecordingEventRelay,
      enabled:
        System.get_env(
          "SERVICERADAR_CAMERA_RECORDING_EVENTS_ENABLED",
          System.get_env("SERVICERADAR_CAMERA_RECORDING_ENABLED", "false")
        ) == "true",
      max_bytes:
        StateBucketSizing.bytes_from_env!(
          "SERVICERADAR_JS_CAMERA_RECORDING_EVENTS_MAX_BYTES",
          67_108_864
        ),
      replicas:
        StateBucketSizing.replicas_from_env!(
          "SERVICERADAR_JS_CAMERA_RECORDING_EVENTS_REPLICAS",
          1
        ),
      # Event retention: whole seconds, or days with a d suffix. Unset or blank
      # means 30 days; an invalid value fails boot naming the variable.
      max_age_seconds: RecordingEventRelay.max_age_seconds_from_env!()

    # The NATS bucket collectors read Zen rule bundles from. Unset or blank means a
    # 1 MiB cap and one replica (the chart sets the datasvc bucket's replica count);
    # an invalid value fails boot naming the variable.
    config :serviceradar_core, RuleBucket,
      max_bytes:
        StateBucketSizing.bytes_from_env!(
          "SERVICERADAR_JS_KV_SERVICERADAR_ZEN_RULES_MAX_BYTES",
          RuleBucket.default_max_bytes()
        ),
      replicas:
        StateBucketSizing.replicas_from_env!(
          "SERVICERADAR_JS_KV_SERVICERADAR_ZEN_RULES_REPLICAS",
          RuleBucket.default_replicas()
        )

    # ---------------------------------------------------------------------------
    # Config blocks owned by the serviceradar_core APPLICATION.
    #
    # serviceradar_core is a path dependency of this release (mix.exs) and its
    # modules run here. But a release evaluates ONLY its own config/runtime.exs, so
    # a `config :serviceradar_core, SomeModule, ...` block written in
    # elixir/serviceradar_core/config/runtime.exs is NEVER applied in this release.
    # Every such block has to be mirrored below, or its env vars are silently inert
    # in production: Application.get_env/3 falls through to the compiled default and
    # nothing logs.
    #
    # Verified 2026-08-27 by RPC against the deployed demo node:
    #
    #   Application.get_env(:serviceradar_core, ServiceRadar.NetworkDiscovery.TopologyGraph)
    #   #=> nil
    #   Application.get_env(:serviceradar_core, :mapper_topology_edge_stale_minutes)
    #   #=> 10080
    #
    # i.e. the key defined immediately above applied correctly while the
    # module-scoped block did not exist at all.
    #
    # Only blocks whose modules actually execute in this release are mirrored.
    # Deliberately NOT mirrored, because nothing in this release reaches them:
    # RemoteAccessSSHCACommandSigner and ServiceRadar.Edge.RemoteAccessSSHCertificates.
    #
    # Keep in sync with elixir/serviceradar_core/config/runtime.exs.
    # ---------------------------------------------------------------------------

    # EventWriter shadow/cutover destination. Helm injects SERVICERADAR_STARROCKS_*
    # on this release; without this block those env vars are inert and Destination
    # reads enabled: false.
    config :serviceradar_core,
           ServiceRadar.Analytics.StarRocks,
           ServiceRadar.Analytics.StarRocks.Env.config()

    config :serviceradar_core, ServiceRadar.Edge.AddonReturns,
      max_bytes:
        StateBucketSizing.bytes_from_env!(
          "SERVICERADAR_JS_ADDON_RETURNS_MAX_BYTES",
          67_108_864
        ),
      replicas:
        StateBucketSizing.replicas_from_env!(
          "SERVICERADAR_JS_ADDON_RETURNS_REPLICAS",
          3
        )

    # Terminal agent_command pruning (platform.agent_commands has a documented
    # bloat history, so these are incident-response levers).
    config :serviceradar_core, ServiceRadar.Edge.AgentCommandCleanupWorker,
      retention_days: "AGENT_COMMAND_RETENTION_DAYS" |> Env.integer(2) |> max(1),
      reschedule_seconds:
        "AGENT_COMMAND_CLEANUP_INTERVAL_SECONDS" |> Env.integer(3_600) |> max(60)

    config :serviceradar_core, ServiceRadar.Jobs.RootSpanRatioWorker,
      threshold: root_span_ratio_threshold,
      min_spans: "SERVICERADAR_ROOT_SPAN_RATIO_MIN_SPANS" |> Env.integer(1000) |> max(1)

    # Canonical-topology rebuild + its mass-deletion guardrail. The guard refuses a
    # stale-prune pass deleting more than canonical_prune_max_fraction of the
    # canonical edges; canonical_prune_guard_override forces a legitimate large
    # prune after a deliberate estate cutover, then should be unset.
    config :serviceradar_core, ServiceRadar.NetworkDiscovery.TopologyGraph,
      canonical_rebuild_heartbeat_ms:
        Env.integer("SERVICERADAR_TOPOLOGY_CANONICAL_REBUILD_HEARTBEAT_MS", 3_600_000),
      canonical_rebuild_min_upsert_floor:
        "SERVICERADAR_TOPOLOGY_CANONICAL_REBUILD_MIN_UPSERT_FLOOR"
        |> Env.integer(0)
        |> max(0),
      canonical_prune_max_fraction:
        "SERVICERADAR_TOPOLOGY_CANONICAL_PRUNE_MAX_PERCENT"
        |> Env.integer(50)
        |> max(1)
        |> min(100)
        |> Kernel./(100),
      canonical_prune_guard_override:
        String.downcase(
          System.get_env("SERVICERADAR_TOPOLOGY_CANONICAL_PRUNE_GUARD_OVERRIDE", "false")
        ) in [
          "1",
          "true",
          "yes",
          "on"
        ]

    # Workload-identity snapshot skip guard.
    config :serviceradar_core, ServiceRadar.WorkloadIdentity,
      skip_guard_enabled: System.get_env("SERVICERADAR_WORKLOAD_IDENTITY_SKIP_GUARD", "1") != "0",
      skip_guard_heartbeat_ms:
        Env.integer("SERVICERADAR_WORKLOAD_IDENTITY_SKIP_GUARD_HEARTBEAT_MS", 1_800_000)

    # Notification firehose stream size and replica count (a discard-old buffer,
    # reconciled on the first publish per node). Unset or blank means 1 GiB / R3;
    # an invalid value fails boot.
    config :serviceradar_core, StreamPublisher,
      max_bytes:
        StateBucketSizing.bytes_from_env!(
          "SERVICERADAR_JS_NOTIFICATIONS_MAX_BYTES",
          StreamPublisher.default_max_bytes()
        ),
      replicas:
        StateBucketSizing.replicas_from_env!(
          "SERVICERADAR_JS_NOTIFICATIONS_REPLICAS",
          StreamPublisher.default_replicas()
        )

    config :serviceradar_core, ThreatIntelRawPayloadStore,
      jetstream_bucket:
        System.get_env("SERVICERADAR_OTX_RAW_BUCKET", "serviceradar_threat_intel"),
      jetstream_ttl_seconds: Env.integer("SERVICERADAR_OTX_RAW_TTL_SECONDS", 0),
      jetstream_max_bucket_size:
        StateBucketSizing.bytes_from_env!(
          "SERVICERADAR_OTX_RAW_MAX_BUCKET_BYTES",
          ThreatIntelRawPayloadStore.default_max_bucket_bytes()
        ),
      jetstream_max_chunk_size: Env.integer("SERVICERADAR_OTX_RAW_MAX_CHUNK_BYTES", nil),
      jetstream_replicas: Env.integer("SERVICERADAR_OTX_RAW_REPLICAS", 1),
      jetstream_storage: otx_raw_storage

    # Default agent mTLS certificate lifetime in days (unset: 90). Core, web-ng and the
    # agent-gateway must agree; a value outside 7..365 stops the boot here.
    config :serviceradar_core,
           :agent_cert_validity_days,
           ServiceRadar.Edge.CertificateLifetimePolicy.parse_default_validity_days!(
             System.get_env("AGENT_CERT_VALIDITY_DAYS")
           )

    config :serviceradar_core, :spiffe,
      mode: :filesystem,
      trust_domain: System.get_env("SPIFFE_TRUST_DOMAIN", "serviceradar.local"),
      cert_dir: System.get_env("SPIFFE_CERT_DIR", "/etc/serviceradar/certs")

    config :serviceradar_core,
      egress_proxy: ServiceRadar.HTTP.EgressProxy.from_env()

    config :serviceradar_core,
      mapper_topology_edge_stale_minutes:
        Env.integer("SERVICERADAR_MAPPER_TOPOLOGY_EDGE_STALE_MINUTES", 180)

    config :serviceradar_core,
      mtr_automation_enabled: mtr_automation_enabled,
      mtr_retention_days: "MTR_RETENTION_DAYS" |> Env.integer(30) |> max(1) |> min(395),
      mtr_automation_baseline_enabled: mtr_stage_enabled.("MTR_AUTOMATION_BASELINE_ENABLED"),
      mtr_automation_trigger_enabled: mtr_stage_enabled.("MTR_AUTOMATION_TRIGGER_ENABLED"),
      mtr_automation_consensus_enabled: mtr_stage_enabled.("MTR_AUTOMATION_CONSENSUS_ENABLED")

    # SyncIngestorQueue and SyncIngestor sizing, rendered by Helm from
    # core.syncIngestor. serviceradar_core applies these in prod only, so this does
    # too. The worker timeout is a per-chunk budget and must be a positive integer.
    if config_env() == :prod do
      sync_ingestor_worker_timeout_ms =
        case Env.integer("SYNC_INGESTOR_WORKER_TIMEOUT_MS", nil) do
          ms when is_integer(ms) and ms > 0 -> ms
          _ -> 120_000
        end

      config :serviceradar_core,
        sync_ingestor_async: System.get_env("SYNC_INGESTOR_ASYNC", "true") in ~w(true 1 yes),
        sync_ingestor_batch_concurrency: Env.integer("SYNC_INGESTOR_BATCH_CONCURRENCY", 2),
        sync_ingestor_coalesce_ms: Env.integer("SYNC_INGESTOR_COALESCE_MS", 250),
        sync_ingestor_max_inflight: Env.integer("SYNC_INGESTOR_MAX_INFLIGHT", 2),
        sync_ingestor_queue_max_chunks: Env.integer("SYNC_INGESTOR_QUEUE_MAX_CHUNKS", 10),
        sync_ingestor_worker_timeout_ms: sync_ingestor_worker_timeout_ms
    end

    # Native add-on packages the seeders publish, rendered by Helm from
    # core.netprobeAddon, core.workloadIdentityAddon and core.endpointInventoryAddon
    # (the OTel collector add-on has no chart values yet). Without signed artifacts
    # a seeder stages the manifest version instead of approving it.
    native_addon_package_env = fn prefix ->
      artifacts =
        case System.get_env("SERVICERADAR_#{prefix}_ADDON_ARTIFACTS") do
          json when is_binary(json) and json != "" ->
            case Jason.decode(json) do
              {:ok, %{} = map} -> map
              _ -> %{}
            end

          _ ->
            %{}
        end

      Enum.reduce(
        [version: "VERSION", source_oci_ref: "OCI_REF", source_oci_digest: "OCI_DIGEST"],
        [artifacts: artifacts],
        fn {key, suffix}, config ->
          case System.get_env("SERVICERADAR_#{prefix}_ADDON_#{suffix}") do
            value when is_binary(value) and value != "" -> Keyword.put(config, key, value)
            _ -> config
          end
        end
      )
    end

    config :serviceradar_core,
      netprobe_native_addon_package: native_addon_package_env.("NETPROBE"),
      otel_collector_native_addon_package: native_addon_package_env.("OTEL_COLLECTOR"),
      workload_identity_native_addon_package: native_addon_package_env.("WORKLOAD_IDENTITY"),
      endpoint_inventory_native_addon_package: native_addon_package_env.("ENDPOINT_INVENTORY")

    # Gates RDP-capable agent release artifacts. Helm renders it on core and web-ng.
    config :serviceradar_core,
      remote_access_desktop_rdp_enabled:
        System.get_env("SERVICERADAR_REMOTE_ACCESS_DESKTOP_RDP_ENABLED", "false") in ~w(true 1 yes)

    # Settings serviceradar_core/config/runtime.exs applies in prod only, with the
    # same variables, defaults and bounds. Several are rendered by Helm on the core
    # pod; until they were read here, the code defaults applied whatever was set.
    if config_env() == :prod do
      parse_bool_env = fn env_name, default ->
        case System.get_env(env_name) do
          nil -> default
          value -> String.downcase(value) in ["1", "true", "yes", "on"]
        end
      end

      # RetentionWorker treats 0 detail days as "disabled"; unset or non-positive
      # summary days means "keep forever".
      ansible_retention_run_summary_days =
        case Env.integer("ANSIBLE_RETENTION_RUN_SUMMARY_DAYS", 0) do
          days when is_integer(days) and days > 0 -> days
          _ -> nil
        end

      sweep_srql_page_limit =
        case Env.integer("SWEEP_SRQL_PAGE_LIMIT", nil) do
          limit when is_integer(limit) and limit > 0 -> limit
          _ -> 500
        end

      config :serviceradar_core,
        ansible_retention_run_detail_days:
          "ANSIBLE_RETENTION_RUN_DETAIL_DAYS" |> Env.integer(90) |> max(0),
        ansible_retention_run_summary_days: ansible_retention_run_summary_days,
        ansible_retention_interval_seconds:
          "ANSIBLE_RETENTION_INTERVAL_SECONDS" |> Env.integer(86_400) |> max(3_600),
        awx_controller_health_interval_seconds:
          "AWX_CONTROLLER_HEALTH_INTERVAL_SECONDS" |> Env.integer(30) |> max(5),
        awx_run_watchdog_interval_seconds:
          "AWX_RUN_WATCHDOG_INTERVAL_SECONDS" |> Env.integer(60) |> max(30),
        awx_schedule_evaluator_interval_seconds:
          "AWX_SCHEDULE_EVALUATOR_INTERVAL_SECONDS" |> Env.integer(60) |> max(30),
        # No default here: this file is also evaluated by the migrations Job, which has
        # no writable temporary directory. GitCatalogSyncWorker picks the fallback when
        # it first needs a directory.
        ansible_catalog_base_dir: System.get_env("ANSIBLE_CATALOG_BASE_DIR"),
        device_enrichment_rules_dir:
          System.get_env(
            "DEVICE_ENRICHMENT_RULES_DIR",
            "/var/lib/serviceradar/rules/device-enrichment"
          )

      # Prefix-tag flow enrichment. Enable enrichment only after its migrations are
      # applied everywhere EventWriter inserts.
      config :serviceradar_core,
        prefix_tag_enrichment_enabled:
          parse_bool_env.("SERVICERADAR_PREFIX_TAG_ENRICHMENT_ENABLED", false),
        prefix_tag_provider_trie_enabled:
          parse_bool_env.("SERVICERADAR_PREFIX_TAG_PROVIDER_TRIE_ENABLED", true),
        threat_intel_engine_match_enabled:
          parse_bool_env.("SERVICERADAR_THREAT_INTEL_ENGINE_MATCH_ENABLED", true),
        geo_tag_derivation_enabled:
          parse_bool_env.("SERVICERADAR_GEO_TAG_DERIVATION_ENABLED", false),
        prefix_tags_loader_enabled:
          parse_bool_env.("SERVICERADAR_PREFIX_TAGS_LOADER_ENABLED", true)

      config :serviceradar_core,
        sweep_srql_page_limit: sweep_srql_page_limit,
        topology_endpoint_identity_promotion_enabled:
          parse_bool_env.("SERVICERADAR_TOPOLOGY_ENDPOINT_IDENTITY_PROMOTION", false),
        topology_v2_contract_consumption_enabled:
          parse_bool_env.("SERVICERADAR_TOPOLOGY_V2_CONSUMPTION_ENABLED", true)
    end

    # Shared WebRTC ICE credential provider. core-elx mints for its own ExWebRTC
    # peers, and only for external TURN servers: it sends straight to the browser's
    # relay address on the deployment's own relay.
    config :serviceradar_core,
           ServiceRadar.WebRTC.IceCredentials,
           ServiceRadar.WebRTC.IceCredentials.RuntimeConfig.load!(
             backend: System.get_env("SERVICERADAR_WEBRTC_ICE_BACKEND"),
             ttl_seconds: System.get_env("SERVICERADAR_WEBRTC_ICE_CREDENTIAL_TTL_SECONDS"),
             secret_file: System.get_env("SERVICERADAR_WEBRTC_TURN_SHARED_SECRET_FILE"),
             turn_urls_json: System.get_env("SERVICERADAR_WEBRTC_TURN_URLS_JSON")
           )

    # Status port of the TURN relays, as host:port. The host resolves to one address
    # per relay. Unset: no relay is monitored.
    config :serviceradar_core,
           ServiceRadar.WebRTC.RelayMonitor,
           ServiceRadar.WebRTC.RelayMonitor.Config.load!(
             System.get_env("SERVICERADAR_WEBRTC_RELAY_STATUS_ADDRESS")
           )

    # UDP ports and local networks camera and remote desktop WebRTC peers bind.
    # Unset: ephemeral ports on every address.
    config :serviceradar_core_elx,
           MediaPorts,
           port_range: System.get_env("SERVICERADAR_WEBRTC_MEDIA_PORT_RANGE"),
           cidrs: System.get_env("SERVICERADAR_WEBRTC_MEDIA_CIDRS")

    # Keep authenticated desktop viewers and ingress actors bounded. These are
    # deliberately runtime-tunable so operators can size the media plane without
    # weakening owner-bound authorization.
    config :serviceradar_core_elx,
      remote_desktop_webrtc_max_viewers_per_session:
        max(
          Env.integer("SERVICERADAR_REMOTE_ACCESS_DESKTOP_WEBRTC_MAX_VIEWERS_PER_SESSION", 2),
          1
        ),
      remote_desktop_webrtc_max_viewers_per_actor:
        max(Env.integer("SERVICERADAR_REMOTE_ACCESS_DESKTOP_WEBRTC_MAX_VIEWERS_PER_ACTOR", 4), 1),
      remote_desktop_webrtc_max_viewers_global:
        max(Env.integer("SERVICERADAR_REMOTE_ACCESS_DESKTOP_WEBRTC_MAX_VIEWERS_GLOBAL", 64), 1),
      remote_desktop_media_ingress_idle_timeout_ms:
        max(
          Env.integer("SERVICERADAR_REMOTE_ACCESS_DESKTOP_INGRESS_IDLE_TIMEOUT_MS", 60_000),
          1_000
        )

    # Host of the TURN server that relays straight to the media ports. Remote desktop
    # peers get the browser's ICE servers and must not allocate on this one.
    config :serviceradar_core_elx,
      webrtc_single_hop_turn_host: System.get_env("SERVICERADAR_WEBRTC_SINGLE_HOP_TURN_HOST")
  end
end
