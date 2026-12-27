import Config

alias Geolix.Adapter.MMDB2
alias Oban.Plugins.Cron
alias ServiceRadar.Audit.AuditEventRelay
alias ServiceRadar.Automation.Ansible.FileCallbackResponsePolicyProvider
alias ServiceRadar.Automation.CallbackGrants.RuntimeConfig
alias ServiceRadar.Camera.RecordingEventRelay
alias ServiceRadar.Edge.AddonRecordsStream
alias ServiceRadar.EventWriter.Config
alias ServiceRadar.EventWriter.Processors.AnalyticsSignals
alias ServiceRadar.Inventory.ExposureDimensionRelay
alias ServiceRadar.Inventory.ExposureTransitionRelay
alias ServiceRadar.Jobs.AlertsRetentionWorker
alias ServiceRadar.Jobs.RefreshTraceSummariesWorker
alias ServiceRadar.Jobs.SecurityEventsRetentionWorker
alias ServiceRadar.NATS.StateBucketSizing
alias ServiceRadar.Notifications.ContinuationWorker, as: NotificationContinuationWorker
alias ServiceRadar.Notifications.DeliveryRetentionWorker, as: NotificationRetentionWorker
alias ServiceRadar.Notifications.DispatchSchedule
alias ServiceRadar.Notifications.PluginTarget, as: NotificationPluginTarget
alias ServiceRadar.Notifications.ReceiptWorker, as: NotificationReceiptWorker
alias ServiceRadar.Notifications.SilenceExpiryWorker, as: NotificationSilenceExpiryWorker
alias ServiceRadar.Notifications.StreamPublisher
alias ServiceRadar.Observability.ApiEventsRetentionWorker
alias ServiceRadar.Observability.CapacityForecasting.Worker, as: CapacityForecastingWorker
alias ServiceRadar.Observability.DataRetentionWorker
alias ServiceRadar.Observability.ProductionSchedule
alias ServiceRadar.Observability.SeasonalDisposition.Worker, as: SeasonalDispositionWorker
alias ServiceRadar.Observability.ThreatIntelRawPayloadStore
alias ServiceRadar.Observability.Zen.RuleBucket
alias ServiceRadar.Security.AuditVersionRetentionWorker
alias ServiceRadarCoreElx.CameraRelay.MediaPorts

for name <- ~w(SPIFFE_MODE DATASVC_SEC_MODE) do
  mode = name |> System.get_env("") |> String.trim() |> String.downcase()

  if mode in ~w(spiffe spire workload_api) do
    raise ArgumentError,
          "#{name}=#{mode} is no longer supported; see https://docs.serviceradar.cloud/docs/migrating-off-spire"
  end
end

# Fail closed on invalid ingestion bounds; do not silently enable a larger queue.
ingestion_positive_env = fn name, default ->
  case System.get_env(name) do
    value when value in [nil, ""] ->
      default

    value ->
      case Integer.parse(value) do
        {number, ""} when number > 0 -> number
        _ -> raise ArgumentError, "invalid ingestion setting #{name}"
      end
  end
end

ingestion_lane_bytes = ingestion_positive_env.("SERVICERADAR_INGESTION_LANE_MAX_BYTES", 32 * 1_024 * 1_024)
ingestion_config = Application.get_env(:serviceradar_core, ServiceRadar.Ingestion.Supervisor, [])

ingestion_config =
  Keyword.put(
    ingestion_config,
    :status,
    Keyword.put(Keyword.get(ingestion_config, :status, []), :max_bytes, ingestion_lane_bytes)
  )

callback_deployment =
  RuntimeConfig.callback_deployment_config!(%{
    enabled: System.get_env("SERVICERADAR_AUTOMATION_CALLBACKS_ENABLED", "false"),
    credential_type_id: System.get_env("SERVICERADAR_AUTOMATION_CALLBACK_AWX_CREDENTIAL_TYPE_ID"),
    organization_id: System.get_env("SERVICERADAR_AUTOMATION_CALLBACK_AWX_ORGANIZATION_ID"),
    injector_digest: System.get_env("SERVICERADAR_AUTOMATION_CALLBACK_AWX_INJECTOR_DIGEST"),
    response_policy_file: System.get_env("SERVICERADAR_AUTOMATION_CALLBACK_RESPONSE_POLICY_FILE")
  })

{nvr_client_config_file, nvr_client_token_file} =
  case {System.get_env("SERVICERADAR_NVR_CLIENT_CONFIG_FILE"), System.get_env("SERVICERADAR_NVR_CLIENT_TOKEN_FILE")} do
    {cfg, tok} when cfg in [nil, ""] and tok in [nil, ""] ->
      {nil, nil}

    {cfg, tok} when is_binary(cfg) and is_binary(tok) ->
      if Path.type(cfg) == :absolute and Path.type(tok) == :absolute do
        {cfg, tok}
      else
        raise ArgumentError,
              "SERVICERADAR_NVR_CLIENT_CONFIG_FILE and SERVICERADAR_NVR_CLIENT_TOKEN_FILE must be absolute paths"
      end

    _ ->
      raise ArgumentError,
            "SERVICERADAR_NVR_CLIENT_CONFIG_FILE and SERVICERADAR_NVR_CLIENT_TOKEN_FILE must be configured together"
  end

# phoenix_live_view optionally depends on lazy_html. When that app is present in
# the release, its compile-time env must match at boot or Config.Provider aborts.
config :lazy_html, :inspect_extra_newline, true

config :serviceradar_core,
       ServiceRadar.Ingestion.Supervisor,
       Keyword.put(
         ingestion_config,
         :memory_budget_bytes,
         ingestion_positive_env.("SERVICERADAR_INGESTION_MEMORY_BUDGET_BYTES", 4 * 1_024 * 1_024 * 1_024)
       )

# Merged device availability: writers record availability evidence, from which core
# resolves each device. "false" switches evidence capture off.
config :serviceradar_core, ServiceRadar.Inventory.Availability,
  evidence_capture: System.get_env("SERVICERADAR_AVAILABILITY_EVIDENCE_CAPTURE", "true") != "false"

config :serviceradar_core, ServiceRadar.Inventory.SyncIngestorQueue,
  max_bytes: ingestion_positive_env.("SERVICERADAR_SYNC_INGESTION_MAX_BYTES", 64 * 1_024 * 1_024)

# This release hosts callback result coordination and recovery from
# serviceradar_core. Those internal continuations use persisted authority and
# must never receive the web tier's bearer HMAC keyring.
config :serviceradar_core, :automation_callback_grants, []
config :serviceradar_core, ServiceRadar.Observability.StatefulAlertEngine.Rollout.runtime_config!()

config :serviceradar_core_elx, :camera_nvr_client_config_file, nvr_client_config_file
config :serviceradar_core_elx, :camera_nvr_client_token_file, nvr_client_token_file

# Opt-in permits only explicit one-shot capture; it does not start recorders.
config :serviceradar_core_elx,
       :camera_recording_enabled,
       System.get_env("SERVICERADAR_CAMERA_RECORDING_ENABLED", "false") == "true"

config :serviceradar_core_elx,
       :camera_recording_spool_root,
       System.get_env("SERVICERADAR_CAMERA_RECORDING_SPOOL_ROOT")

# Provisioned identity of the recording storage lifetime. It follows that volume
# across rescheduling and changes on replacement; never derive it from a pod/PID.
config :serviceradar_core_elx,
       :camera_recording_storage_id,
       ServiceRadar.Camera.RecordingStorageIdentity.resolve!(
         System.get_env("SERVICERADAR_CAMERA_RECORDING_STORAGE_ID"),
         System.get_env("SERVICERADAR_CAMERA_RECORDING_IDENTITY_FILE"),
         System.get_env("SERVICERADAR_CAMERA_RECORDING_MEMBER")
       )

if is_map(callback_deployment) do
  envelope_key =
    "SERVICERADAR_AUTOMATION_CALLBACK_ENVELOPE_KEY_FILE"
    |> System.get_env()
    |> RuntimeConfig.load_envelope_key_file!()

  config :serviceradar_core,
         FileCallbackResponsePolicyProvider,
         callback_deployment.response_policy_provider_config

  config :serviceradar_core,
         :automation_callback_awx_credential_contract,
         callback_deployment.credential_contract

  config :serviceradar_core,
         :automation_callback_response_policy_provider,
         callback_deployment.response_policy_provider

  config :serviceradar_core,
    automation_launch_envelope_key: envelope_key,
    automation_launch_envelope_key_id: System.get_env("SERVICERADAR_AUTOMATION_CALLBACK_ENVELOPE_KEY_ID", "current")
end

parse_int_env = fn env_name, default ->
  case System.get_env(env_name) do
    nil ->
      default

    "" ->
      default

    value ->
      case Integer.parse(value) do
        {int, ""} -> int
        _ -> default
      end
  end
end

read_secret_env = fn env_name, file_env_name ->
  case System.get_env(env_name) do
    nil ->
      case System.get_env(file_env_name) do
        nil -> nil
        "" -> nil
        path -> path |> File.read!() |> String.trim()
      end

    "" ->
      nil

    value ->
      value
  end
end

# Keep in sync with elixir/serviceradar_core/config/runtime.exs. Unset selects
# the chart hub account. An empty or illegal value stays unusable so bootstrap
# returns nats_account_unconfigured. This release does not load the library runtime.
nats_account_name =
  case System.get_env("SERVICERADAR_NATS_ACCOUNT_NAME") do
    nil ->
      "SERVICERADAR"

    value ->
      name = String.trim(value)

      if name != "" and Regex.match?(~r/\A[A-Za-z0-9_-]+\z/, name), do: name, else: ""
  end

# Broker expiry is independent of the short-lived admission policy snapshot.
nats_certificate_grant_ttl =
  case Integer.parse(System.get_env("SERVICERADAR_NATS_CERTIFICATE_GRANT_TTL_SECONDS", "43200")) do
    {seconds, ""} when seconds > 0 -> seconds
    _ -> raise "SERVICERADAR_NATS_CERTIFICATE_GRANT_TTL_SECONDS must be a positive integer"
  end

chart_identity_partition = System.get_env("SERVICERADAR_OTX_PARTITION", "")

config :serviceradar, :nats_account_name, nats_account_name
config :serviceradar, :nats_certificate_grant_ttl_seconds, nats_certificate_grant_ttl

# Chart certificate inventory inputs are documented in docs/managed-component-certificates.md.
config :serviceradar,
       :nats_chart_identities_file,
       System.get_env("SERVICERADAR_NATS_CHART_IDENTITIES_FILE")

if chart_identity_partition != "" do
  config :serviceradar, :nats_chart_identity_partition_id, chart_identity_partition
end

# The NATS certificate authorization signing seeds the chart mounts from the
# issuer Secret when certificate authorization is on. When set, the mounted
# seeds are used and a stored signing record is ignored.
config :serviceradar,
       :nats_callout_seeds_dir,
       System.get_env("SERVICERADAR_NATS_CALLOUT_SEEDS_DIR")

# Rendered by the chart from nats.certificateAuthorization.enabled and
# (nats.leafnodes.enabled and nats.certificateAuthorization.enabled) so core
# can report hub readiness without inspecting the broker configuration.
config :serviceradar,
       :nats_certificate_authorization_enabled,
       System.get_env("SERVICERADAR_NATS_CERTIFICATE_AUTHORIZATION_ENABLED") == "true"

config :serviceradar,
       :nats_infrastructure_certs_dir,
       System.get_env("SERVICERADAR_NATS_INFRASTRUCTURE_CERTS_DIR")

config :serviceradar,
       :nats_infrastructure_root_file,
       System.get_env("SERVICERADAR_NATS_INFRASTRUCTURE_ROOT_FILE")

config :serviceradar,
       :nats_leaf_listener_enabled,
       System.get_env("SERVICERADAR_NATS_LEAF_LISTENER_ENABLED") == "true"

config :serviceradar,
       :nats_mqtt_allow_insecure_plaintext,
       System.get_env("SERVICERADAR_NATS_MQTT_ALLOW_INSECURE_PLAINTEXT") == "true"

config :serviceradar,
       :nats_mqtt_enabled,
       System.get_env("SERVICERADAR_NATS_MQTT_ENABLED") == "true"

case Integer.parse(System.get_env("SERVICERADAR_NATS_MQTT_MAX_PAYLOAD", "65536")) do
  {bytes, ""} when bytes > 0 ->
    config :serviceradar, :nats_mqtt_max_payload, bytes

  _ ->
    raise "SERVICERADAR_NATS_MQTT_MAX_PAYLOAD must be a positive integer"
end

# The chart's built-in NATS identities (serviceradar-nats-static-users ConfigMap).
# Unset, or a missing file, leaves every adopted component on its stored grant.
config :serviceradar,
       :nats_static_users_file,
       System.get_env("SERVICERADAR_NATS_STATIC_USERS_FILE")

# The chart's runtime certificate rotation record (runtime-cert-rotation.json in
# the runtime certificate Secret). Unset, or a missing file, records nothing.
config :serviceradar,
       :runtime_cert_rotation_file,
       System.get_env("SERVICERADAR_RUNTIME_CERT_ROTATION_FILE")

# The file-based edge issuer key of releases before the key moved into CNPG. Core imports its
# seed once, on the first boot that finds no stored key (ServiceRadar.Edge.IssuerKey), so
# signatures made with it keep verifying. Never read again once a key is stored.
config :serviceradar_core,
       :edge_issuer_key_import_file,
       System.get_env("SERVICERADAR_EDGE_ISSUER_KEY_FILE")

# =============================================================================
# Logger level override
# =============================================================================
# Production defaults to :info (see prod.exs); the hot-path per-message logs are
# Logger.debug, so :info keeps useful breadcrumbs without the self-telemetry
# storm. Operators tune verbosity at runtime via SERVICERADAR_LOG_LEVEL — e.g.
# =debug to surface the hot-path traces, =warning to quiet it. Invalid values
# fall back to :info rather than crashing boot.
if config_env() == :prod do
  log_level =
    case System.get_env("SERVICERADAR_LOG_LEVEL") do
      value when is_binary(value) and value != "" ->
        case String.downcase(value) do
          level when level in ~w(emergency alert critical error warning notice info debug) ->
            String.to_existing_atom(level)

          _ ->
            :info
        end

      _ ->
        :info
    end

  config :logger, level: log_level
end

edge_crypto_secret =
  read_secret_env.("SERVICERADAR_EDGE_CRYPTO_SECRET", "SERVICERADAR_EDGE_CRYPTO_SECRET_FILE") ||
    read_secret_env.("EDGE_ONBOARDING_ENCRYPTION_KEY", "EDGE_ONBOARDING_ENCRYPTION_KEY_FILE")

if is_binary(edge_crypto_secret) and String.trim(edge_crypto_secret) != "" do
  config :serviceradar_core, :crypto_secret, String.trim(edge_crypto_secret)
end

netflow_security_refresh_reschedule_seconds =
  "NETFLOW_SECURITY_REFRESH_INTERVAL_SECONDS"
  |> System.get_env()
  |> case do
    nil -> 86_400
    "" -> 86_400
    _ -> max(parse_int_env.("NETFLOW_SECURITY_REFRESH_INTERVAL_SECONDS", 86_400), 86_400)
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
      parse_int_env.(
        "NETFLOW_SECURITY_REFRESH_CACHE_TTL_SECONDS",
        netflow_security_refresh_reschedule_seconds
      )
  end

# =============================================================================
# OpenTelemetry Configuration
# =============================================================================
# All OTEL exporter config MUST live here — runtime.exs runs before OTP apps
# start, so the opentelemetry SDK picks up these values at boot.
otel_endpoint = System.get_env("OTEL_EXPORTER_OTLP_ENDPOINT")

config :serviceradar_core, ServiceRadar.Observability.NetflowSecurityRefreshWorker,
  reschedule_seconds: netflow_security_refresh_reschedule_seconds,
  cache_ttl_seconds: netflow_security_refresh_cache_ttl_seconds

if otel_endpoint do
  ssl_opts = ServiceRadar.Telemetry.OtelSetup.ssl_options()
  otel_rpc_timeout_ms = parse_int_env.("OTEL_EXPORTER_OTLP_TIMEOUT_MS", 30_000)
  otel_retry_max_attempts = parse_int_env.("OTEL_EXPORTER_OTLP_RETRY_MAX_ATTEMPTS", 3)
  otel_retry_base_delay_ms = parse_int_env.("OTEL_EXPORTER_OTLP_RETRY_BASE_DELAY_MS", 500)
  otel_retry_max_delay_ms = parse_int_env.("OTEL_EXPORTER_OTLP_RETRY_MAX_DELAY_MS", 10_000)

  # Root sampling ratio for internally-rooted spans (Ecto self-writes, Oban
  # housekeeping, EventWriter batches, re-ingested self-telemetry). The SDK
  # default sampler is parent_based{root: always_on}, which exports 100% of
  # these and drives a self-ingestion feedback loop (export -> collector ->
  # NATS -> EventWriter -> CNPG -> fresh Ecto spans -> export ...). Sampling
  # the root decision down to ~5% breaks that amplifier while remote-parented
  # spans (real cross-service traffic) are always kept. Tunable via
  # OTEL_TRACES_SAMPLER_ARG without a rebuild; bad values fall back to 0.05.
  otel_root_sample_ratio =
    case System.get_env("OTEL_TRACES_SAMPLER_ARG") do
      value when is_binary(value) and value != "" ->
        case Float.parse(value) do
          {ratio, _rest} when ratio >= 0.0 and ratio <= 1.0 -> ratio
          _ -> 0.05
        end

      _ ->
        0.05
    end

  config :opentelemetry,
    span_processor: :batch,
    # Keep real cross-service traces (remote-parented) while thinning
    # internally-rooted self-telemetry spans to OTEL_TRACES_SAMPLER_ARG.
    sampler:
      {:parent_based,
       %{
         root: {:trace_id_ratio_based, otel_root_sample_ratio},
         remote_parent_sampled: :always_on,
         remote_parent_not_sampled: :always_off,
         local_parent_sampled: :always_on,
         local_parent_not_sampled: :always_off
       }},
    traces_exporter:
      {:serviceradar_otel_exporter_traces_otlp,
       %{
         rpc_timeout_ms: otel_rpc_timeout_ms,
         retry_max_attempts: otel_retry_max_attempts,
         retry_base_delay_ms: otel_retry_base_delay_ms,
         retry_max_delay_ms: otel_retry_max_delay_ms
       }}

  # Log exporter uses the same endpoint/protocol/TLS as traces
  config :opentelemetry_experimental,
    otlp_protocol: :grpc,
    otlp_endpoint: otel_endpoint,
    ssl_options: ssl_opts

  config :opentelemetry_exporter,
    otlp_protocol: :grpc,
    # No endpoint configured — disable export to avoid connection errors
    otlp_endpoint: otel_endpoint,
    ssl_options: ssl_opts
else
  config :opentelemetry,
    traces_exporter: :none
end

# =============================================================================
# GeoLite2 MMDB / GeoIP Configuration
# =============================================================================
# The core release must configure Geolix itself at runtime so enrichment workers
# can perform local GeoIP/ASN lookups (no external calls at query time).
geolite_dir = System.get_env("GEOLITE_MMDB_DIR", "/var/lib/serviceradar/geoip")

geolite_city_enabled =
  "GEOLITE_CITY_ENABLED"
  |> System.get_env("false")
  |> String.downcase()
  |> Kernel.in(["1", "true", "yes", "on"])

base_geolite_dbs = [
  %{
    id: :geolite2_asn,
    adapter: MMDB2,
    source: Path.join(geolite_dir, "GeoLite2-ASN.mmdb")
  },
  %{
    id: :geolite2_country,
    adapter: MMDB2,
    source: Path.join(geolite_dir, "GeoLite2-Country.mmdb")
  }
]

city_geolite_dbs =
  (geolite_city_enabled &&
     [
       %{
         id: :geolite2_city,
         adapter: MMDB2,
         source: Path.join(geolite_dir, "GeoLite2-City.mmdb")
       }
     ]) || []

ipinfo_dbs = [
  %{
    id: :ipinfo_lite,
    adapter: MMDB2,
    source: Path.join(geolite_dir, "ipinfo_lite.mmdb")
  }
]

# =============================================================================
# Cluster Configuration
# =============================================================================
hosted_cluster_contract =
  case System.get_env("SERVICERADAR_HOSTED_CLUSTER_CONTRACT") do
    nil ->
      %{}

    raw ->
      case Jason.decode(raw) do
        {:ok, contract} when is_map(contract) -> contract
        _ -> %{}
      end
  end

cluster_strategy =
  get_in(hosted_cluster_contract, ["strategy"]) ||
    "CLUSTER_STRATEGY"
    |> System.get_env("epmd")
    |> String.downcase()

cluster_enabled =
  case get_in(hosted_cluster_contract, ["enabled"]) do
    value when is_boolean(value) -> value
    _ -> System.get_env("CLUSTER_ENABLED", "true") in ~w(true 1 yes)
  end

topologies =
  if cluster_enabled do
    case cluster_strategy do
      "kubernetes" ->
        namespace = System.get_env("NAMESPACE", "serviceradar")
        kubernetes_selector = System.get_env("KUBERNETES_SELECTOR", "app=serviceradar")
        kubernetes_node_basename = System.get_env("KUBERNETES_NODE_BASENAME", "serviceradar")

        [
          serviceradar: [
            strategy: Cluster.Strategy.Kubernetes,
            config: [
              mode: :dns,
              kubernetes_node_basename: kubernetes_node_basename,
              kubernetes_selector: kubernetes_selector,
              kubernetes_namespace: namespace,
              polling_interval: 5_000
            ]
          ]
        ]

      "dns" ->
        dns_query =
          get_in(hosted_cluster_contract, ["core", "dns_query"]) ||
            System.get_env("CLUSTER_DNS_QUERY", "serviceradar.local")

        node_basename =
          get_in(hosted_cluster_contract, ["core", "node_basename"]) ||
            System.get_env("CLUSTER_NODE_BASENAME", "serviceradar")

        [
          serviceradar: [
            strategy: Cluster.Strategy.DNSPoll,
            config: [
              polling_interval: 5_000,
              query: dns_query,
              node_basename: node_basename
            ]
          ]
        ]

      "epmd" ->
        hosts_str = System.get_env("CLUSTER_HOSTS", "")

        # libcluster's Epmd strategy requires node-NAME atoms, and deployment-specific
        # hostnames have no pre-known whitelist, so `String.to_existing_atom` is not an
        # option here. CLUSTER_HOSTS is trusted operator config, but bound the atom
        # creation regardless: drop blanks/dupes and cap the count so a malformed env var
        # can never grow the atom table without bound.
        hosts =
          hosts_str
          |> String.split(",", trim: true)
          |> Enum.map(&String.trim/1)
          |> Enum.reject(&(&1 == ""))
          |> Enum.uniq()
          |> Enum.take(256)
          |> Enum.map(&String.to_atom/1)

        if hosts == [] do
          []
        else
          [
            serviceradar: [
              strategy: Cluster.Strategy.Epmd,
              config: [hosts: hosts]
            ]
          ]
        end

      "gossip" ->
        gossip_port = String.to_integer(System.get_env("CLUSTER_GOSSIP_PORT", "45892"))
        gossip_secret = System.get_env("CLUSTER_GOSSIP_SECRET")

        if gossip_secret do
          [
            serviceradar: [
              strategy: Cluster.Strategy.Gossip,
              config: [
                port: gossip_port,
                if_addr: "0.0.0.0",
                multicast_addr: "230.1.1.1",
                multicast_ttl: 1,
                secret: gossip_secret
              ]
            ]
          ]
        else
          []
        end

      _ ->
        []
    end
  else
    []
  end

geolite_dbs = base_geolite_dbs ++ city_geolite_dbs ++ ipinfo_dbs

config :geolix, databases: ServiceRadar.Observability.GeoIP.present_databases(geolite_dbs)

config :serviceradar_core,
  geolite_mmdb_dir: geolite_dir,
  geolite_databases: geolite_dbs

if topologies != [] do
  config :libcluster, topologies: topologies
end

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
  retention_days: "AGENT_COMMAND_RETENTION_DAYS" |> parse_int_env.(2) |> max(1),
  reschedule_seconds: "AGENT_COMMAND_CLEANUP_INTERVAL_SECONDS" |> parse_int_env.(3_600) |> max(60)

config :serviceradar_core, ServiceRadar.Jobs.RootSpanRatioWorker,
  threshold: root_span_ratio_threshold,
  min_spans: "SERVICERADAR_ROOT_SPAN_RATIO_MIN_SPANS" |> parse_int_env.(1000) |> max(1)

# Canonical-topology rebuild + its mass-deletion guardrail. The guard refuses a
# stale-prune pass deleting more than canonical_prune_max_fraction of the
# canonical edges; canonical_prune_guard_override forces a legitimate large
# prune after a deliberate estate cutover, then should be unset.
config :serviceradar_core, ServiceRadar.NetworkDiscovery.TopologyGraph,
  canonical_rebuild_heartbeat_ms: parse_int_env.("SERVICERADAR_TOPOLOGY_CANONICAL_REBUILD_HEARTBEAT_MS", 3_600_000),
  canonical_rebuild_min_upsert_floor:
    "SERVICERADAR_TOPOLOGY_CANONICAL_REBUILD_MIN_UPSERT_FLOOR"
    |> parse_int_env.(0)
    |> max(0),
  canonical_prune_max_fraction:
    "SERVICERADAR_TOPOLOGY_CANONICAL_PRUNE_MAX_PERCENT"
    |> parse_int_env.(50)
    |> max(1)
    |> min(100)
    |> Kernel./(100),
  canonical_prune_guard_override:
    String.downcase(System.get_env("SERVICERADAR_TOPOLOGY_CANONICAL_PRUNE_GUARD_OVERRIDE", "false")) in [
      "1",
      "true",
      "yes",
      "on"
    ]

# Workload-identity snapshot skip guard.
config :serviceradar_core, ServiceRadar.WorkloadIdentity,
  skip_guard_enabled: System.get_env("SERVICERADAR_WORKLOAD_IDENTITY_SKIP_GUARD", "1") != "0",
  skip_guard_heartbeat_ms: parse_int_env.("SERVICERADAR_WORKLOAD_IDENTITY_SKIP_GUARD_HEARTBEAT_MS", 1_800_000)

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
  jetstream_bucket: System.get_env("SERVICERADAR_OTX_RAW_BUCKET", "serviceradar_threat_intel"),
  jetstream_ttl_seconds: parse_int_env.("SERVICERADAR_OTX_RAW_TTL_SECONDS", 0),
  jetstream_max_bucket_size:
    StateBucketSizing.bytes_from_env!(
      "SERVICERADAR_OTX_RAW_MAX_BUCKET_BYTES",
      ThreatIntelRawPayloadStore.default_max_bucket_bytes()
    ),
  jetstream_max_chunk_size: parse_int_env.("SERVICERADAR_OTX_RAW_MAX_CHUNK_BYTES", nil),
  jetstream_replicas: parse_int_env.("SERVICERADAR_OTX_RAW_REPLICAS", 1),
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
  mapper_topology_edge_stale_minutes: parse_int_env.("SERVICERADAR_MAPPER_TOPOLOGY_EDGE_STALE_MINUTES", 180)

config :serviceradar_core,
  mtr_automation_enabled: mtr_automation_enabled,
  mtr_retention_days: "MTR_RETENTION_DAYS" |> parse_int_env.(30) |> max(1) |> min(395),
  mtr_automation_baseline_enabled: mtr_stage_enabled.("MTR_AUTOMATION_BASELINE_ENABLED"),
  mtr_automation_trigger_enabled: mtr_stage_enabled.("MTR_AUTOMATION_TRIGGER_ENABLED"),
  mtr_automation_consensus_enabled: mtr_stage_enabled.("MTR_AUTOMATION_CONSENSUS_ENABLED")

# SyncIngestorQueue and SyncIngestor sizing, rendered by Helm from
# core.syncIngestor. serviceradar_core applies these in prod only, so this does
# too. The worker timeout is a per-chunk budget and must be a positive integer.
if config_env() == :prod do
  sync_ingestor_worker_timeout_ms =
    case parse_int_env.("SYNC_INGESTOR_WORKER_TIMEOUT_MS", nil) do
      ms when is_integer(ms) and ms > 0 -> ms
      _ -> 120_000
    end

  config :serviceradar_core,
    sync_ingestor_async: System.get_env("SYNC_INGESTOR_ASYNC", "true") in ~w(true 1 yes),
    sync_ingestor_batch_concurrency: parse_int_env.("SYNC_INGESTOR_BATCH_CONCURRENCY", 2),
    sync_ingestor_coalesce_ms: parse_int_env.("SYNC_INGESTOR_COALESCE_MS", 250),
    sync_ingestor_max_inflight: parse_int_env.("SYNC_INGESTOR_MAX_INFLIGHT", 2),
    sync_ingestor_queue_max_chunks: parse_int_env.("SYNC_INGESTOR_QUEUE_MAX_CHUNKS", 10),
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
    case parse_int_env.("ANSIBLE_RETENTION_RUN_SUMMARY_DAYS", 0) do
      days when is_integer(days) and days > 0 -> days
      _ -> nil
    end

  sweep_srql_page_limit =
    case parse_int_env.("SWEEP_SRQL_PAGE_LIMIT", nil) do
      limit when is_integer(limit) and limit > 0 -> limit
      _ -> 500
    end

  config :serviceradar_core,
    ansible_retention_run_detail_days: "ANSIBLE_RETENTION_RUN_DETAIL_DAYS" |> parse_int_env.(90) |> max(0),
    ansible_retention_run_summary_days: ansible_retention_run_summary_days,
    ansible_retention_interval_seconds: "ANSIBLE_RETENTION_INTERVAL_SECONDS" |> parse_int_env.(86_400) |> max(3_600),
    awx_controller_health_interval_seconds: "AWX_CONTROLLER_HEALTH_INTERVAL_SECONDS" |> parse_int_env.(30) |> max(5),
    awx_run_watchdog_interval_seconds: "AWX_RUN_WATCHDOG_INTERVAL_SECONDS" |> parse_int_env.(60) |> max(30),
    awx_schedule_evaluator_interval_seconds: "AWX_SCHEDULE_EVALUATOR_INTERVAL_SECONDS" |> parse_int_env.(60) |> max(30),
    # No default here: this file is also evaluated by the migrations Job, which has
    # no writable temporary directory. GitCatalogSyncWorker picks the fallback when
    # it first needs a directory.
    ansible_catalog_base_dir: System.get_env("ANSIBLE_CATALOG_BASE_DIR"),
    device_enrichment_rules_dir:
      System.get_env("DEVICE_ENRICHMENT_RULES_DIR", "/var/lib/serviceradar/rules/device-enrichment")

  # Prefix-tag flow enrichment. Enable enrichment only after its migrations are
  # applied everywhere EventWriter inserts.
  config :serviceradar_core,
    prefix_tag_enrichment_enabled: parse_bool_env.("SERVICERADAR_PREFIX_TAG_ENRICHMENT_ENABLED", false),
    prefix_tag_provider_trie_enabled: parse_bool_env.("SERVICERADAR_PREFIX_TAG_PROVIDER_TRIE_ENABLED", true),
    threat_intel_engine_match_enabled: parse_bool_env.("SERVICERADAR_THREAT_INTEL_ENGINE_MATCH_ENABLED", true),
    geo_tag_derivation_enabled: parse_bool_env.("SERVICERADAR_GEO_TAG_DERIVATION_ENABLED", false),
    prefix_tags_loader_enabled: parse_bool_env.("SERVICERADAR_PREFIX_TAGS_LOADER_ENABLED", true)

  config :serviceradar_core,
    sweep_srql_page_limit: sweep_srql_page_limit,
    topology_endpoint_identity_promotion_enabled:
      parse_bool_env.("SERVICERADAR_TOPOLOGY_ENDPOINT_IDENTITY_PROMOTION", false),
    topology_v2_contract_consumption_enabled: parse_bool_env.("SERVICERADAR_TOPOLOGY_V2_CONSUMPTION_ENABLED", true)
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
       ServiceRadar.WebRTC.RelayMonitor.Config.load!(System.get_env("SERVICERADAR_WEBRTC_RELAY_STATUS_ADDRESS"))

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
    max(parse_int_env.("SERVICERADAR_REMOTE_ACCESS_DESKTOP_WEBRTC_MAX_VIEWERS_PER_SESSION", 2), 1),
  remote_desktop_webrtc_max_viewers_per_actor:
    max(parse_int_env.("SERVICERADAR_REMOTE_ACCESS_DESKTOP_WEBRTC_MAX_VIEWERS_PER_ACTOR", 4), 1),
  remote_desktop_webrtc_max_viewers_global:
    max(parse_int_env.("SERVICERADAR_REMOTE_ACCESS_DESKTOP_WEBRTC_MAX_VIEWERS_GLOBAL", 64), 1),
  remote_desktop_media_ingress_idle_timeout_ms:
    max(
      parse_int_env.("SERVICERADAR_REMOTE_ACCESS_DESKTOP_INGRESS_IDLE_TIMEOUT_MS", 60_000),
      1_000
    )

# Host of the TURN server that relays straight to the media ports. Remote desktop
# peers get the browser's ICE servers and must not allocate on this one.
config :serviceradar_core_elx,
  webrtc_single_hop_turn_host: System.get_env("SERVICERADAR_WEBRTC_SINGLE_HOP_TURN_HOST")

if config_env() == :prod do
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
            {:ok, contents} -> String.trim(contents)
            {:error, reason} -> raise "failed to read CLOAK_KEY_FILE #{path}: #{inspect(reason)}"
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
      case read_secret_env.("PLUGIN_STORAGE_SIGNING_SECRET", "PLUGIN_STORAGE_SIGNING_SECRET_FILE") do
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
    registries_enabled: System.get_env("SERVICERADAR_CORE_REGISTRIES_ENABLED", "true") in ~w(true 1 yes),
    run_startup_migrations: System.get_env("SERVICERADAR_CORE_RUN_MIGRATIONS", "false") in ~w(true 1 yes),
    docs_bundle_loader_enabled: System.get_env("SERVICERADAR_DOCS_BUNDLE_LOADER_ENABLED", "true") in ~w(true 1 yes),
    docs_bundle_dir: System.get_env("SERVICERADAR_DOCS_BUNDLE_DIR"),
    cluster_enabled: cluster_enabled,
    cluster_coordinator: cluster_coordinator,
    # StatusHandler processes agent-gateway push results (sync ingestor, DIRE)
    status_handler_enabled: System.get_env("STATUS_HANDLER_ENABLED", "true") in ~w(true 1 yes)

  config :serviceradar_core_elx, :metrics,
    enabled: System.get_env("SERVICERADAR_CORE_METRICS_ENABLED", "true") in ~w(true 1 yes),
    ip: {0, 0, 0, 0},
    port: parse_int_env.("SERVICERADAR_CORE_METRICS_PORT", 9090)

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

  pool_size = parse_int_env.("POOL_SIZE", 10)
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

  control_repo_pool_size = parse_int_env.("CONTROL_REPO_POOL_SIZE", 5)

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

  oban_enabled = System.get_env("SERVICERADAR_CORE_OBAN_ENABLED", "true") in ~w(true 1 yes)
  oban_node = System.get_env("OBAN_NODE")

  oban_notifier =
    case "OBAN_NOTIFIER" |> System.get_env("postgres") |> String.downcase() do
      value when value in ["pg", "process_group", "process-groups"] -> Oban.Notifiers.PG
      _ -> Oban.Notifiers.Postgres
    end

  alerts_retention_days = parse_int_env.("ALERT_RETENTION_DAYS", 3)
  alerts_retention_batch_size = parse_int_env.("ALERT_RETENTION_BATCH_SIZE", 10_000)
  alerts_retention_max_batches = parse_int_env.("ALERT_RETENTION_MAX_BATCHES", 100)

  observability_retention_batch_size =
    "SERVICERADAR_OBSERVABILITY_RETENTION_BATCH_SIZE" |> parse_int_env.(50_000) |> max(1)

  trace_summary_retention_days =
    "SERVICERADAR_TRACE_SUMMARY_RETENTION_DAYS" |> parse_int_env.(3) |> max(1)

  otel_traces_retention_days =
    "SERVICERADAR_OTEL_TRACES_RETENTION_DAYS" |> parse_int_env.(3) |> max(1)

  logs_retention_days = "SERVICERADAR_LOGS_RETENTION_DAYS" |> parse_int_env.(30) |> max(1)

  otel_traces_chunk_interval_hours =
    "SERVICERADAR_OTEL_TRACES_CHUNK_INTERVAL_HOURS" |> parse_int_env.(6) |> max(1)

  logs_chunk_interval_hours =
    "SERVICERADAR_LOGS_CHUNK_INTERVAL_HOURS" |> parse_int_env.(24) |> max(1)

  otel_metrics_retention_days =
    "SERVICERADAR_OTEL_METRICS_RETENTION_DAYS" |> parse_int_env.(30) |> max(1)

  otel_metric_points_retention_days =
    "SERVICERADAR_OTEL_METRIC_POINTS_RETENTION_DAYS" |> parse_int_env.(30) |> max(1)

  ocsf_events_retention_days =
    "SERVICERADAR_OCSF_EVENTS_RETENTION_DAYS" |> parse_int_env.(14) |> max(1)

  raw_metrics_retention_days =
    "SERVICERADAR_RAW_METRICS_RETENTION_DAYS" |> parse_int_env.(7) |> max(1)

  capacity_forecasts_retention_days =
    "SERVICERADAR_CAPACITY_FORECASTS_RETENTION_DAYS" |> parse_int_env.(395) |> max(1)

  adhoc_scan_results_retention_days =
    "SERVICERADAR_ADHOC_SCAN_RESULTS_RETENTION_DAYS" |> parse_int_env.(30) |> max(1)

  service_status_retention_days =
    "SERVICERADAR_SERVICE_STATUS_RETENTION_DAYS" |> parse_int_env.(14) |> max(1)

  endpoint_inventory_history_retention_days =
    "SERVICERADAR_ENDPOINT_INVENTORY_HISTORY_RETENTION_DAYS" |> parse_int_env.(395) |> max(1)

  spans_red_retention_days =
    "SERVICERADAR_SPANS_RED_RETENTION_DAYS" |> parse_int_env.(90) |> max(1)

  otel_metrics_hourly_stats_retention_days =
    "SERVICERADAR_OTEL_METRICS_HOURLY_STATS_RETENTION_DAYS" |> parse_int_env.(90) |> max(1)

  # Unset or invalid stays nil, and the worker applies the 14-day migration
  # default.
  traces_stats_retention_days =
    case System.get_env("SERVICERADAR_TRACES_STATS_RETENTION_DAYS") do
      value when value in [nil, ""] ->
        nil

      value ->
        case Integer.parse(value) do
          {int, ""} when int > 0 -> int
          _ -> nil
        end
    end

  otel_metrics_chunk_interval_hours =
    "SERVICERADAR_OTEL_METRICS_CHUNK_INTERVAL_HOURS" |> parse_int_env.(24) |> max(1)

  otel_metric_points_chunk_interval_hours =
    "SERVICERADAR_OTEL_METRIC_POINTS_CHUNK_INTERVAL_HOURS" |> parse_int_env.(6) |> max(1)

  ocsf_events_chunk_interval_hours =
    "SERVICERADAR_OCSF_EVENTS_CHUNK_INTERVAL_HOURS" |> parse_int_env.(6) |> max(1)

  raw_metrics_chunk_interval_hours =
    "SERVICERADAR_RAW_METRICS_CHUNK_INTERVAL_HOURS" |> parse_int_env.(24) |> max(1)

  capacity_forecasts_chunk_interval_hours =
    "SERVICERADAR_CAPACITY_FORECASTS_CHUNK_INTERVAL_HOURS" |> parse_int_env.(24) |> max(1)

  # Missing, blank, or non-positive means no ceiling. The worker then keeps
  # each dataset's own window. A positive value caps raw CNPG telemetry.
  cnpg_telemetry_default_days =
    case System.get_env("SERVICERADAR_CNPG_TELEMETRY_DEFAULT_DAYS") do
      value when value in [nil, ""] ->
        nil

      value ->
        case Integer.parse(value) do
          {int, ""} when int > 0 -> int
          _ -> nil
        end
    end

  # Enable AshOban scheduler - core-elx is the only service that should run schedulers
  ash_oban_scheduler_enabled =
    System.get_env("SERVICERADAR_ASH_OBAN_SCHEDULER_ENABLED", "true") in ~w(true 1 yes)

  capacity_forecasting_enabled =
    "SERVICERADAR_CAPACITY_FORECASTING_ENABLED"
    |> System.get_env("true")
    |> String.downcase()
    |> Kernel.in(["1", "true", "yes", "on"])

  capacity_forecasting_horizon_seconds =
    "SERVICERADAR_CAPACITY_FORECASTING_HORIZON_SECONDS"
    |> System.get_env("7776000")
    |> String.to_integer()

  capacity_forecasting_warning_horizon_seconds =
    "SERVICERADAR_CAPACITY_FORECASTING_WARNING_HORIZON_SECONDS"
    |> System.get_env(Integer.to_string(capacity_forecasting_horizon_seconds))
    |> String.to_integer()

  capacity_forecasting_emit_verdicts =
    "SERVICERADAR_CAPACITY_FORECASTING_EMIT_VERDICTS"
    |> System.get_env("true")
    |> String.downcase()
    |> Kernel.in(["1", "true", "yes", "on"])

  # Mirrors serviceradar_core's runtime.exs.
  # Lifeline rescues by age alone. It is the last resort, for jobs whose server has
  # no heartbeat (ServiceRadar.Jobs.OrphanRescue), and must never take a live job
  # away, so it waits longer than any job may run.
  oban_lifeline_rescue_after_ms =
    "OBAN_LIFELINE_RESCUE_AFTER_MS"
    |> System.get_env("0")
    |> String.to_integer()
    |> max(ServiceRadar.Jobs.TimeLimit.rescue_after())

  # How long a stopping node waits for executing jobs before killing them. A job
  # killed here starts over on another node (ServiceRadar.Jobs.ServerHeartbeat),
  # so this is what keeps a routine rollout from throwing work away. The chart renders it from
  # core.obanShutdownGracePeriodSeconds and keeps the pod's
  # terminationGracePeriodSeconds above it. Mirrors serviceradar_core's
  # runtime.exs.
  oban_shutdown_grace_period_ms =
    "OBAN_SHUTDOWN_GRACE_PERIOD_MS"
    |> System.get_env(Integer.to_string(to_timeout(minute: 1)))
    |> String.to_integer()

  oban_config = [
    engine: Oban.Engines.Basic,
    repo: ServiceRadar.Repo,
    prefix: "platform",
    notifier: oban_notifier,
    shutdown_grace_period: oban_shutdown_grace_period_ms,
    queues: [
      default: String.to_integer(System.get_env("OBAN_QUEUE_DEFAULT") || "10"),
      exposure_preparation: 1,
      exposure_publication: 1,
      exposure_reconciliation: 1,
      maintenance: String.to_integer(System.get_env("OBAN_QUEUE_MAINTENANCE") || "2"),
      # StatefulAlertEngine.RecoveryWorker's queue. Kept in step with
      # serviceradar_core's runtime.exs; without it the recovery scan never runs here.
      alert_recovery: String.to_integer(System.get_env("OBAN_QUEUE_ALERT_RECOVERY") || "1"),
      topology_world: 1,
      # Mapper graph projection (TopologyProjectionWorker). Kept in step with
      # serviceradar_core's runtime.exs.
      topology_projection: String.to_integer(System.get_env("OBAN_QUEUE_TOPOLOGY_PROJECTION") || "2"),
      alerts: String.to_integer(System.get_env("OBAN_QUEUE_ALERTS") || "5"),
      monitoring: String.to_integer(System.get_env("OBAN_QUEUE_MONITORING") || "5"),
      declarative_checks: String.to_integer(System.get_env("OBAN_QUEUE_DECLARATIVE_CHECKS") || "5"),
      service_checks: String.to_integer(System.get_env("OBAN_QUEUE_SERVICE_CHECKS") || "10"),
      notifications: String.to_integer(System.get_env("OBAN_QUEUE_NOTIFICATIONS") || "5"),
      onboarding: String.to_integer(System.get_env("OBAN_QUEUE_ONBOARDING") || "3"),
      events: String.to_integer(System.get_env("OBAN_QUEUE_EVENTS") || "10"),
      sweeps: String.to_integer(System.get_env("OBAN_QUEUE_SWEEPS") || "20"),
      edge: String.to_integer(System.get_env("OBAN_QUEUE_EDGE") || "10"),
      integrations: String.to_integer(System.get_env("OBAN_QUEUE_INTEGRATIONS") || "5"),
      nats_accounts: String.to_integer(System.get_env("OBAN_QUEUE_NATS_ACCOUNTS") || "3"),
      # Ansible automation queues: catalog sync (AWX job templates + git
      # playbook repositories), run pulse/health/watchdog, and retention. The
      # workers declared these queues but no release configured them, so every
      # ansible job sat `available` forever and runs never advanced.
      ansible_catalog: String.to_integer(System.get_env("OBAN_QUEUE_ANSIBLE_CATALOG") || "4"),
      ansible_pulse: String.to_integer(System.get_env("OBAN_QUEUE_ANSIBLE_PULSE") || "4"),
      ansible_retention: String.to_integer(System.get_env("OBAN_QUEUE_ANSIBLE_RETENTION") || "1"),
      # NVR block archive uploads (ArchiveBlockJob). Bounded concurrency keeps
      # core-to-NVR archive traffic aligned with the NVR's single archive slot per member.
      nvr_archive: String.to_integer(System.get_env("OBAN_QUEUE_NVR_ARCHIVE") || "2")
    ],
    plugins: [
      {Oban.Plugins.Pruner, max_age: 60 * 60 * 24 * 7},
      # An orphaned `executing` row blocks every insert of a worker that is unique
      # over it, so one must never stay for good.
      {Oban.Plugins.Lifeline, rescue_after: oban_lifeline_rescue_after_ms},
      {Cron, crontab: []}
    ],
    peer: Oban.Peers.Database
  ]

  oban_config =
    if oban_node do
      Keyword.put(oban_config, :node, oban_node)
    else
      oban_config
    end

  oban_config =
    if ash_oban_scheduler_enabled do
      domains = Application.get_env(:serviceradar_core, :ash_domains, [])
      AshOban.config(domains, oban_config)
    else
      oban_config
    end

  # Object store retention. `serviceradar_core`'s runtime.exs configures this
  # too, but THIS release is what a deployment actually loads, so a cron entry
  # that exists only there never runs in production. The chart has rendered
  # OBJECT_STORE_RETENTION_* onto the core pod since the feature shipped while
  # this release ignored every one of them: `:object_store_retention` resolved
  # to nil, the worker's own `enabled?` default is false, and no cron entry was
  # ever registered. The mirrored agent-release and native add-on artifacts
  # therefore accumulated forever, and because the object store stream is
  # created DiscardNew with a MaxBytes cap, a full bucket does not evict
  # anything -- it rejects new uploads outright with NATS 10077 "maximum bytes
  # exceeded", which surfaces as a failed agent release import. Keep this entry
  # in step with the one in serviceradar_core/config/runtime.exs.
  object_store_retention_enabled =
    System.get_env("OBJECT_STORE_RETENTION_ENABLED", "true") in ~w(true 1 yes)

  object_store_retention_dry_run =
    System.get_env("OBJECT_STORE_RETENTION_DRY_RUN", "false") in ~w(true 1 yes)

  extra_cron_entries =
    ServiceRadar.Jobs.CoreCrontab.cron_entries() ++
      [
        {"* * * * *", ServiceRadarCoreElx.CameraRecording.LocalRetentionJob, queue: :maintenance},
        {"*/5 * * * *", ServiceRadarCoreElx.CameraRecording.NVRReconcileJob, queue: :maintenance},
        {"*/5 * * * *", ServiceRadarCoreElx.CameraRecording.ArchiveRetentionJob, queue: :nvr_archive},
        {"*/5 * * * *", ServiceRadarCoreElx.CameraRecording.ArchiveCapacityAlertsJob, queue: :maintenance},
        {"27 2 * * *", ServiceRadarCoreElx.CameraRecording.ArchiveTotalsRecountJob, queue: :maintenance}
      ]

  add_cron_entries = fn config, entries ->
    extra_workers = MapSet.new(entries, &elem(&1, 1))

    plugins =
      config
      |> Keyword.get(:plugins, [])
      |> Enum.map(fn
        {Cron, opts} ->
          crontab =
            opts
            |> Keyword.get(:crontab, [])
            |> Enum.reject(&MapSet.member?(extra_workers, elem(&1, 1)))

          {Cron, Keyword.put(opts, :crontab, crontab ++ entries)}

        other ->
          other
      end)

    Keyword.put(config, :plugins, plugins)
  end

  oban_config = add_cron_entries.(oban_config, extra_cron_entries)

  # The mailer is derived from the environment by
  # `ServiceRadar.OutboundMail.RuntimeConfig`, the same module
  # `serviceradar_core`'s own runtime configuration uses, so one set of
  # variables cannot resolve to two different adapters. `SERVICERADAR_LOCAL_MAILER`
  # still selects the in-memory development mailbox; `SERVICERADAR_MAILER_ADAPTER`
  # and `SMTP_RELAY_*` are what a deployment that actually sends mail sets.
  mailer_env = System.get_env()
  local_mailer = ServiceRadar.OutboundMail.RuntimeConfig.local?(mailer_env)

  config :serviceradar_core, AlertsRetentionWorker,
    retention_days: alerts_retention_days,
    batch_size: alerts_retention_batch_size,
    max_batches: alerts_retention_max_batches

  config :serviceradar_core, ApiEventsRetentionWorker,
    retention_days: "API_EVENTS_RETENTION_DAYS" |> parse_int_env.(90) |> max(1)

  # Audit-history retention (Settings -> Audit -> History tables). Two tiers:
  # 90 days for execution-tier version tables, 180 days for config-audit-trail
  # version tables. Every version-table window treats 0 as disabled.
  config :serviceradar_core, AuditVersionRetentionWorker,
    batch_size: "AUDIT_VERSION_RETENTION_BATCH_SIZE" |> parse_int_env.(10_000) |> max(1),
    ansible_playbook_run_days: "AUDIT_RETENTION_ANSIBLE_PLAYBOOK_RUN_DAYS" |> parse_int_env.(90) |> max(0),
    northbound_action_invocation_days:
      "AUDIT_RETENTION_NORTHBOUND_ACTION_INVOCATION_DAYS" |> parse_int_env.(90) |> max(0),
    northbound_action_event_handler_days:
      "AUDIT_RETENTION_NORTHBOUND_ACTION_EVENT_HANDLER_DAYS" |> parse_int_env.(90) |> max(0),
    network_credential_secret_days: "AUDIT_RETENTION_NETWORK_CREDENTIAL_SECRET_DAYS" |> parse_int_env.(180) |> max(0),
    network_credential_rule_days: "AUDIT_RETENTION_NETWORK_CREDENTIAL_RULE_DAYS" |> parse_int_env.(180) |> max(0),
    proxmox_console_session_days: "AUDIT_RETENTION_PROXMOX_CONSOLE_SESSION_DAYS" |> parse_int_env.(180) |> max(0),
    ansible_controller_days: "AUDIT_RETENTION_ANSIBLE_CONTROLLER_DAYS" |> parse_int_env.(180) |> max(0),
    ansible_playbook_days: "AUDIT_RETENTION_ANSIBLE_PLAYBOOK_DAYS" |> parse_int_env.(180) |> max(0),
    ansible_playbook_schedule_days: "AUDIT_RETENTION_ANSIBLE_PLAYBOOK_SCHEDULE_DAYS" |> parse_int_env.(180) |> max(0),
    ansible_playbook_repository_days: "AUDIT_RETENTION_ANSIBLE_PLAYBOOK_REPOSITORY_DAYS" |> parse_int_env.(180) |> max(0),
    northbound_action_provider_days: "AUDIT_RETENTION_NORTHBOUND_ACTION_PROVIDER_DAYS" |> parse_int_env.(180) |> max(0),
    northbound_action_descriptor_days:
      "AUDIT_RETENTION_NORTHBOUND_ACTION_DESCRIPTOR_DAYS" |> parse_int_env.(180) |> max(0),
    visibility_profile_days: "AUDIT_RETENTION_VISIBILITY_PROFILE_DAYS" |> parse_int_env.(180) |> max(0),
    auth_lockout_days: "AUDIT_RETENTION_AUTH_LOCKOUT_DAYS" |> parse_int_env.(180) |> max(0),
    authored_dashboard_days: "AUDIT_RETENTION_AUTHORED_DASHBOARD_DAYS" |> parse_int_env.(180) |> max(0),
    dashboard_report_schedule_days: "AUDIT_RETENTION_DASHBOARD_REPORT_SCHEDULE_DAYS" |> parse_int_env.(180) |> max(0),
    sweep_group_days: "AUDIT_RETENTION_SWEEP_GROUP_DAYS" |> parse_int_env.(180) |> max(0)

  config :serviceradar_core, CapacityForecastingWorker,
    enabled: capacity_forecasting_enabled,
    horizon_seconds: capacity_forecasting_horizon_seconds,
    warning_horizon_seconds: capacity_forecasting_warning_horizon_seconds,
    emit_verdicts?: capacity_forecasting_emit_verdicts,
    min_points: "SERVICERADAR_CAPACITY_FORECASTING_MIN_POINTS" |> parse_int_env.(24) |> max(1),
    seasonal_period: "SERVICERADAR_CAPACITY_FORECASTING_SEASONAL_PERIOD" |> parse_int_env.(24) |> max(1),
    # Comma-separated source names; the worker validates against the known
    # source list at run time. A non-empty Settings value overrides this.
    default_source_opt_ins: ProductionSchedule.capacity_source_opt_ins()

  config :serviceradar_core, DataRetentionWorker,
    batch_size: observability_retention_batch_size,
    trace_summary_retention_days: trace_summary_retention_days,
    otel_traces_retention_days: otel_traces_retention_days,
    logs_retention_days: logs_retention_days,
    otel_metrics_retention_days: otel_metrics_retention_days,
    otel_metric_points_retention_days: otel_metric_points_retention_days,
    ocsf_events_retention_days: ocsf_events_retention_days,
    raw_metrics_retention_days: raw_metrics_retention_days,
    capacity_forecasts_retention_days: capacity_forecasts_retention_days,
    adhoc_scan_results_retention_days: adhoc_scan_results_retention_days,
    service_status_retention_days: service_status_retention_days,
    endpoint_inventory_history_retention_days: endpoint_inventory_history_retention_days,
    spans_red_retention_days: spans_red_retention_days,
    traces_stats_retention_days: traces_stats_retention_days,
    otel_metrics_hourly_stats_retention_days: otel_metrics_hourly_stats_retention_days,
    cnpg_telemetry_default_days: cnpg_telemetry_default_days,
    otel_traces_chunk_interval_hours: otel_traces_chunk_interval_hours,
    logs_chunk_interval_hours: logs_chunk_interval_hours,
    otel_metrics_chunk_interval_hours: otel_metrics_chunk_interval_hours,
    otel_metric_points_chunk_interval_hours: otel_metric_points_chunk_interval_hours,
    ocsf_events_chunk_interval_hours: ocsf_events_chunk_interval_hours,
    raw_metrics_chunk_interval_hours: raw_metrics_chunk_interval_hours,
    capacity_forecasts_chunk_interval_hours: capacity_forecasts_chunk_interval_hours,
    timeseries_metrics_retention_days: "SERVICERADAR_TIMESERIES_METRICS_RETENTION_DAYS" |> parse_int_env.(7) |> max(1),
    timeseries_metrics_compress_after_hours:
      "SERVICERADAR_TIMESERIES_METRICS_COMPRESS_AFTER_HOURS" |> parse_int_env.(2) |> max(1),
    timeseries_metrics_chunk_interval_hours:
      "SERVICERADAR_TIMESERIES_METRICS_CHUNK_INTERVAL_HOURS" |> parse_int_env.(4) |> max(1),
    # DataRetentionWorker floors this at 7 days, clear of the rollups' 5-day refresh window.
    hourly_rollup_retention_days: "SERVICERADAR_HOURLY_ROLLUP_RETENTION_DAYS" |> parse_int_env.(395) |> max(1),
    sweep_host_result_retention_days: "SERVICERADAR_SWEEP_HOST_RESULT_RETENTION_DAYS" |> parse_int_env.(7) |> max(1),
    sweep_execution_retention_days: "SERVICERADAR_SWEEP_EXECUTION_RETENTION_DAYS" |> parse_int_env.(30) |> max(1),
    trivy_retention_days: "SERVICERADAR_TRIVY_RETENTION_DAYS" |> parse_int_env.(30) |> max(1),
    endpoint_inventory_retention_days: "SERVICERADAR_ENDPOINT_INVENTORY_RETENTION_DAYS" |> parse_int_env.(30) |> max(1),
    dataset_snapshot_retention_days: "SERVICERADAR_DATASET_SNAPSHOT_RETENTION_DAYS" |> parse_int_env.(2) |> max(1),
    dataset_snapshot_keep_last: "SERVICERADAR_DATASET_SNAPSHOT_KEEP_LAST" |> parse_int_env.(1) |> max(0),
    topology_link_retention_days: "SERVICERADAR_TOPOLOGY_LINK_RETENTION_DAYS" |> parse_int_env.(30) |> max(1)

  # Notification continuation, silence expiry, and delivery retention. Kept in
  # step with serviceradar_core's own runtime.exs through
  # ServiceRadar.Notifications.DispatchSchedule -- this one is what the release
  # actually loads.
  config :serviceradar_core,
         NotificationContinuationWorker,
         DispatchSchedule.continuation_worker_config()

  # The platform-resident serviceradar-agent that runs :control_plane wasm
  # notification plugins (design D3, tasks 3.3.1). There is deliberately no
  # default: guessing an agent id would dispatch notifications to whichever
  # agent happened to match, so an unset value fails the delivery with
  # `platform_agent_unconfigured` instead.
  config :serviceradar_core,
         NotificationPluginTarget,
         platform_agent_uid: System.get_env("SERVICERADAR_NOTIFICATION_PLATFORM_AGENT_ID"),
         platform_agent_partition_id: System.get_env("SERVICERADAR_NOTIFICATION_PLATFORM_AGENT_PARTITION")

  config :serviceradar_core,
         NotificationReceiptWorker,
         DispatchSchedule.receipt_worker_config()

  config :serviceradar_core,
         NotificationRetentionWorker,
         DispatchSchedule.delivery_retention_worker_config()

  config :serviceradar_core,
         NotificationSilenceExpiryWorker,
         DispatchSchedule.silence_expiry_worker_config()

  config :serviceradar_core, Oban, if(oban_enabled, do: oban_config, else: false)
  config :serviceradar_core, RefreshTraceSummariesWorker, retention_days: trace_summary_retention_days

  config :serviceradar_core,
         SeasonalDispositionWorker,
         ProductionSchedule.seasonal_disposition_worker_config()

  # Closes SecurityEventsRetentionWorker's config gap: its window was a
  # hardcoded Elixir default with no Helm/env override. Default stays 90,
  # so this is a no-op at deploy time unless an operator sets the var.
  # Event windows clamp at 1 day; 0 is not a disable. Kept in step with
  # serviceradar_core's runtime.exs -- this file is what the release loads.
  config :serviceradar_core, SecurityEventsRetentionWorker,
    retention_days: "SECURITY_EVENTS_RETENTION_DAYS" |> parse_int_env.(90) |> max(1)

  config :serviceradar_core, ServiceRadar.ControlRepo, control_repo_opts

  # Milliseconds between ingestion lane metric frames (one timeseries_metrics row per
  # lane metric per core node each frame).
  config :serviceradar_core, ServiceRadar.Ingestion.RuntimeMetrics,
    interval_ms: "SERVICERADAR_INGESTION_METRICS_INTERVAL_MS" |> parse_int_env.(30_000) |> max(1_000)

  config :serviceradar_core, ServiceRadar.Repo, repo_opts
  config :serviceradar_core, :oban_enabled, oban_enabled

  config :serviceradar_core, :object_store_retention,
    enabled?: object_store_retention_enabled,
    dry_run?: object_store_retention_dry_run,
    agent_release_keep_latest:
      String.to_integer(System.get_env("OBJECT_STORE_RETENTION_AGENT_RELEASE_KEEP_LATEST") || "1"),
    native_addon_orphan_grace_seconds:
      String.to_integer(System.get_env("OBJECT_STORE_RETENTION_NATIVE_ADDON_ORPHAN_GRACE_SECONDS") || "604800"),
    datasvc_timeout_ms: String.to_integer(System.get_env("OBJECT_STORE_RETENTION_DATASVC_TIMEOUT_MS") || "30000")

  config :serviceradar_core, :platform_sync_component_id, platform_sync_component_id
  config :serviceradar_core, :start_ash_oban_scheduler, ash_oban_scheduler_enabled

  config :serviceradar_core,
    dgraph_url: System.get_env("DGRAPH_URL"),
    dgraph_host: System.get_env("DGRAPH_HOST"),
    dgraph_port: parse_int_env.("DGRAPH_PORT", 9080),
    dgraph_tls_mode: System.get_env("DGRAPH_TLS_MODE", "disable")

  # Operator-set stale thresholds for the scheduled anomaly workers; the
  # worker modules' own defaults apply when unset.
  for {key, value} <- ProductionSchedule.app_env() do
    config :serviceradar_core, key, value
  end

  config :serviceradar_core,
         ServiceRadar.Mailer,
         ServiceRadar.OutboundMail.RuntimeConfig.mailer_config(mailer_env)

  if local_mailer do
    config :swoosh, local: true
  else
    # Left as prod.exs set it (`Swoosh.ApiClient.Req`) rather than forced to
    # `false`: an API adapter with no HTTP client raises on every send, and
    # this branch is now reached by a deployment that configured a real one.
    config :swoosh, local: false
  end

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
           "nats.serviceradar", present_env.("EVENT_WRITER_NATS_CREDS_FILE") || present_env.("NATS_CREDS_FILE")}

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
      consumer_pull_batch_size: String.to_integer(System.get_env("EVENT_WRITER_CONSUMER_PULL_BATCH_SIZE") || "16"),
      # JetStream sizes of every stream EventWriter creates, from
      # SERVICERADAR_JS_<STREAM>_MAX_BYTES and the SERVICERADAR_JS_{EVENTS,FLOWS,
      # ARANCINI_CAUSAL}_FALLBACK_{MAX_BYTES,REPLICAS} fallbacks (the Helm chart
      # renders them from the budget it checked). Unset or blank means the
      # compiled default; any other non-positive or non-integer value fails boot
      # naming the variable. Config.load/0 applies them to the streams below.
      jetstream_sizes: Config.jetstream_sizes_from_env!(),
      streams: [
        %{
          name: "EVENTS",
          stream_name: "events",
          subject: "events.>",
          processor: ServiceRadar.EventWriter.Processors.Events,
          batch_size: 100,
          batch_timeout: 1_000
        },
        %{
          name: "PDNS_OCSF",
          stream_name: "events",
          subject: "pdns.ocsf",
          processor: ServiceRadar.EventWriter.Processors.PowerDNS,
          batch_size: 100,
          batch_timeout: 1_000
        },
        %{
          name: "FALCO",
          # Align with the serviceradar_core tree + Config.default_streams/0:
          # no deployment provisions a `falco_events` stream / `falco.>`
          # subject (the mismatch produced constant 404 polls on demo); the
          # working definition rides the shared `events` stream.
          stream_name: "events",
          subject: "falco.logs",
          processor: ServiceRadar.EventWriter.Processors.FalcoEvents,
          batch_size: 100,
          batch_timeout: 1_000
        },
        %{
          name: "TRIVY",
          stream_name: "trivy_reports",
          subject: "trivy.report.>",
          processor: ServiceRadar.EventWriter.Processors.TrivyReports,
          batch_size: 100,
          batch_timeout: 1_000
        },
        # Public VIP / Gateway ownership inventory (add-k8s-public-endpoint-inventory).
        # Filter must overlap stream subjects created by serviceradar-k8s-inventory
        # (inventory.k8s.public_endpoints[+.>]), not the broader inventory.k8s.>.
        %{
          name: "K8S_INVENTORY",
          stream_name: "k8s_inventory",
          subject: "inventory.k8s.public_endpoints",
          processor: ServiceRadar.EventWriter.Processors.K8sPublicEndpoints,
          batch_size: 1,
          batch_timeout: 2_000,
          stream_retention: "limits",
          stream_storage: "file",
          stream_discard: "old",
          stream_max_bytes: 1_073_741_824,
          stream_max_age: 86_400_000_000_000
        },
        Config.k8s_nodes_stream(),
        %{
          name: "OTEL_METRICS",
          stream_name: "events",
          subject: "otel.metrics.>",
          processor: ServiceRadar.EventWriter.Processors.OtelMetrics,
          batch_size: 100,
          batch_timeout: 1_000
        },
        %{
          name: "OTEL_TRACES",
          stream_name: "events",
          subject: "otel.traces.>",
          processor: ServiceRadar.EventWriter.Processors.OtelTraces,
          batch_size: 100,
          batch_timeout: 1_000
        },
        %{
          name: "LOGS",
          stream_name: "events",
          subject: "logs.>",
          processor: ServiceRadar.EventWriter.Processors.Logs,
          batch_size: 100,
          batch_timeout: 1_000
        },
        %{
          name: "METRICS",
          stream_name: "metrics",
          subject: "metrics.>",
          processor: ServiceRadar.EventWriter.Processors.Metrics,
          batch_size: 500,
          batch_timeout: 500,
          stream_retention: "limits",
          stream_storage: "file",
          stream_discard: "old",
          stream_replicas: 3,
          stream_max_bytes: 1_073_741_824,
          stream_max_age: 1_800_000_000_000,
          consumer_pull_batch_size: 4,
          consumer_max_deliver: -1
        },
        # Ad-hoc scan and MTR results; definitions shared with
        # Config.default_streams/0. Nothing else creates these streams, so an
        # entry missing here refuses every publish to its subject.
        Config.scan_results_stream(),
        Config.mtr_results_stream(),
        Config.mqtt_events_stream(),
        Config.availability_transitions_stream(),
        Config.rum_beacons_stream(),
        Config.exposure_transitions_stream(),
        Config.exposure_dimensions_stream(),
        Config.exposure_snapshots_stream(),
        %{
          name: "BMP_CAUSAL",
          stream_name: "events",
          subject: "bmp.events.>",
          processor: AnalyticsSignals,
          batch_size: 100,
          batch_timeout: 1_000
        },
        %{
          name: "ARANCINI_CAUSAL",
          stream_name: "ARANCINI_CAUSAL",
          subject: "arancini.updates.>",
          processor: AnalyticsSignals,
          batch_size: 100,
          batch_timeout: 1_000
        },
        %{
          name: "ARANCINI_PEERS",
          stream_name: "ARANCINI_CAUSAL",
          subject: "arancini.peers.>",
          processor: AnalyticsSignals,
          batch_size: 100,
          batch_timeout: 1_000
        },
        %{
          name: "ARANCINI_ROUTERS",
          stream_name: "ARANCINI_CAUSAL",
          subject: "arancini.routers.>",
          processor: ServiceRadar.EventWriter.Processors.BmpRouterState,
          batch_size: 100,
          batch_timeout: 1_000
        },
        %{
          name: "SIEM_CAUSAL",
          stream_name: "events",
          subject: "siem.events.>",
          processor: AnalyticsSignals,
          batch_size: 100,
          batch_timeout: 1_000
        },
        # Anomaly/capacity verdicts and inventory signals share the
        # `analytics_predictions` stream (restore-anomaly-alerting design D9);
        # definitions shared with Config.default_streams/0 so the retention
        # stanza cannot drift.
        Config.analytics_predictions_stream(),
        Config.analytics_inventory_stream(),
        # Durable edge records the agent gateway publishes with PubAck, their
        # audit and security-quarantine routes, and EventWriter's dead-letter
        # for records whose projection kept failing; shared with
        # Config.default_streams/0.
        Config.edge_record_stream(),
        Config.edge_record_audit_stream(),
        Config.edge_record_security_quarantine_stream(),
        Config.edge_record_recovery_stream(),
        Config.edge_record_dead_letter_stream(),
        Config.webhook_records_stream()
        # No ATTRIBUTED_FLOW registration: flow.attributed.> is a retired
        # demo-canary route with no production publisher (see
        # remove-flow-events-drain-consumers). Do not re-add an
        # attributed-flow subject, stream, or durable here.
      ],
      # Dedicated demand domain for raw flows on JetStream stream `flows`.
      # Optional EVENT_WRITER_FLOW_* tuning is applied below only when set so
      # per-stream custom values are not clobbered by release defaults.
      flow_streams: Config.default_flow_streams()

    # Optional flow pipeline overrides (env only — never inject hard-coded defaults).
    if v = System.get_env("EVENT_WRITER_FLOW_CONSUMER_PULL_BATCH_SIZE") do
      config :serviceradar_core, ServiceRadar.EventWriter, flow_consumer_pull_batch_size: String.to_integer(v)
    end

    if v = System.get_env("EVENT_WRITER_FLOW_MAX_ACK_PENDING") do
      config :serviceradar_core, ServiceRadar.EventWriter, flow_max_ack_pending: String.to_integer(v)
    end

    if v = System.get_env("EVENT_WRITER_FLOW_PULL_EXPIRES_NS") do
      config :serviceradar_core, ServiceRadar.EventWriter, flow_pull_expires_ns: String.to_integer(v)
    end

    config :serviceradar_core, :event_writer_enabled, event_writer_enabled

    config :serviceradar_core,
           :host_slice_subscriber_enabled,
           event_writer_enabled and
             System.get_env("EVENT_WRITER_HOST_SLICE_SUBSCRIBER_ENABLED", "false") in ~w(true 1 yes)
  end
end
