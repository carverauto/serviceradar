import Config

alias ServiceRadar.Automation.Ansible.FileCallbackResponsePolicyProvider
alias ServiceRadar.Automation.CallbackGrants.RuntimeConfig
alias ServiceRadar.BootConfig.Env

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

ingestion_lane_bytes =
  ingestion_positive_env.("SERVICERADAR_INGESTION_LANE_MAX_BYTES", 32 * 1_024 * 1_024)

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
         ingestion_positive_env.(
           "SERVICERADAR_INGESTION_MEMORY_BUDGET_BYTES",
           4 * 1_024 * 1_024 * 1_024
         )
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

config :serviceradar_core,
       ServiceRadar.Observability.StatefulAlertEngine.Rollout.runtime_config!()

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

case System.get_env("SERVICERADAR_COLLECTOR_ATTESTATION_POLICY_FILE") do
  path when is_binary(path) and path != "" ->
    config :serviceradar, :collector_attestation_policy_file, path

  _ ->
    :ok
end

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
  Env.secret("SERVICERADAR_EDGE_CRYPTO_SECRET", "SERVICERADAR_EDGE_CRYPTO_SECRET_FILE") ||
    Env.secret("EDGE_ONBOARDING_ENCRYPTION_KEY", "EDGE_ONBOARDING_ENCRYPTION_KEY_FILE")

if is_binary(edge_crypto_secret) and String.trim(edge_crypto_secret) != "" do
  config :serviceradar_core, :crypto_secret, String.trim(edge_crypto_secret)
end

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

# =============================================================================
# OpenTelemetry Configuration
# =============================================================================
# Configure exporters through Release.Topology before the OpenTelemetry SDK starts.
otel_endpoint = System.get_env("OTEL_EXPORTER_OTLP_ENDPOINT")

cluster_enabled = ServiceRadar.BootConfig.Release.Topology.configure(otel_endpoint)

config :serviceradar_core, ServiceRadar.Observability.NetflowSecurityRefreshWorker,
  reschedule_seconds: netflow_security_refresh_reschedule_seconds,
  cache_ttl_seconds: netflow_security_refresh_cache_ttl_seconds

ServiceRadar.BootConfig.Release.Ingestion.configure()

if config_env() == :prod do
  ServiceRadar.BootConfig.Release.Database.configure(cluster_enabled)

  ServiceRadar.BootConfig.Release.Jobs.configure()

  ServiceRadar.BootConfig.Release.Messaging.configure()
end
