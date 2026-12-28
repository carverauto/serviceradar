import Config

# Runtime configuration for production deployments.
# This file is executed at runtime, not compile time.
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

# Keep in sync with elixir/serviceradar_core_elx/config/runtime.exs. Unset
# selects the chart hub account. An empty or illegal value stays unusable so
# bootstrap returns nats_account_unconfigured.
nats_account_name =
  case System.get_env("SERVICERADAR_NATS_ACCOUNT_NAME") do
    nil ->
      "SERVICERADAR"

    value ->
      name = String.trim(value)

      if name != "" and Regex.match?(~r/\A[A-Za-z0-9_-]+\z/, name), do: name, else: ""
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

config :serviceradar_core, ServiceRadar.Inventory.SyncIngestorQueue,
  max_bytes: ingestion_positive_env.("SERVICERADAR_SYNC_INGESTION_MAX_BYTES", 64 * 1_024 * 1_024)

config :serviceradar_core,
       ServiceRadar.Observability.StatefulAlertEngine.Rollout.runtime_config!()

if is_map(callback_deployment) do
  # Automation callback bearer verification is file-only: never accept HMAC
  # key material directly from an environment variable where process
  # inspection can expose it. An enabled deployment fails boot when any
  # custody input is missing or malformed.
  verifier_config =
    "SERVICERADAR_AUTOMATION_CALLBACK_HMAC_KEYRING_FILE"
    # Netprobe native add-on package — signed artifact refs for the package seeder.
    # native-addons.yml emits per-arch object_key/sha256/signature refs in its import index;
    # deployments pass them here (as JSON) + the published version so
    # NetprobeAddonPackageSeeder can approve an assignable package. Without artifacts the
    # seeder stages the manifest version (visible, not assignable); version/oci refs are only
    # set when their env vars are present (version otherwise defaults to the in-image manifest).
    |> System.get_env()
    |> RuntimeConfig.load_verifier_file!()

  envelope_key =
    "SERVICERADAR_AUTOMATION_CALLBACK_ENVELOPE_KEY_FILE"
    |> System.get_env()
    |> RuntimeConfig.load_envelope_key_file!()

  callback_origin =
    case System.get_env("SERVICERADAR_AUTOMATION_CALLBACK_ORIGIN") do
      origin when is_binary(origin) and origin != "" ->
        case RuntimeConfig.canonical_callback_origin(origin) do
          {:ok, canonical_origin} -> canonical_origin
          {:error, _reason} -> raise "invalid ServiceRadar automation callback origin"
        end

      _ ->
        raise "ServiceRadar automation callback origin is required"
    end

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
    automation_callback_grants: [verifier_config: verifier_config],
    automation_launch_envelope_key: envelope_key,
    automation_launch_envelope_key_id:
      System.get_env("SERVICERADAR_AUTOMATION_CALLBACK_ENVELOPE_KEY_ID", "current"),
    automation_callback_origin: callback_origin
end

ServiceRadar.BootConfig.Core.Addons.configure()

# Outside the prod-only block so dev and test honor the same environment.
config :serviceradar_core,
       ServiceRadar.Analytics.StarRocks,
       ServiceRadar.Analytics.StarRocks.Env.config()

if config_env() == :prod do
  edge_crypto_secret =
    Env.secret("SERVICERADAR_EDGE_CRYPTO_SECRET", "SERVICERADAR_EDGE_CRYPTO_SECRET_FILE") ||
      Env.secret("EDGE_ONBOARDING_ENCRYPTION_KEY", "EDGE_ONBOARDING_ENCRYPTION_KEY_FILE")

  if is_binary(edge_crypto_secret) and String.trim(edge_crypto_secret) != "" do
    config :serviceradar_core, :crypto_secret, String.trim(edge_crypto_secret)
  end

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

  spiffe_bundle_path = System.get_env("SPIFFE_TRUST_BUNDLE_PATH")

  platform_sync_component_id =
    System.get_env("SERVICERADAR_PLATFORM_SYNC_COMPONENT_ID") || "platform-sync"

  ServiceRadar.BootConfig.Core.Database.configure()

  cluster_enabled =
    ServiceRadar.BootConfig.Core.Topology.configure(
      platform_sync_component_id,
      spiffe_bundle_path
    )

  ServiceRadar.BootConfig.Core.Retention.configure()

  ServiceRadar.BootConfig.Core.Ingestion.configure(cluster_enabled, cloak_key)

  ServiceRadar.BootConfig.Core.Jobs.configure()

  ServiceRadar.BootConfig.Core.Messaging.configure()

  # Outbound mail.
  #
  # The adapter is derived from the environment in exactly one place -
  # `ServiceRadar.OutboundMail.RuntimeConfig` - so this release and
  # `serviceradar_core_elx` cannot resolve different mailers from the same
  # variables. With nothing set it still resolves to `Swoosh.Adapters.Test`,
  # which is what it did before; the difference is that
  # `ServiceRadar.OutboundMail.diagnose/0` now names that state instead of
  # letting every send report success.
end

# Overrides the compile-time `false` in config.exs: an API adapter with no
# HTTP client raises on every send, and config.exs cannot know which adapter
# this deployment picked because it is chosen here. `Req` is already a
# dependency, so this costs nothing when the adapter needs no HTTP client.
if config_env() == :prod do
  mailer_env = System.get_env()

  config :serviceradar_core,
         ServiceRadar.Mailer,
         ServiceRadar.OutboundMail.RuntimeConfig.mailer_config(mailer_env)

  config :swoosh, :api_client, Swoosh.ApiClient.Req
  config :swoosh, local: ServiceRadar.OutboundMail.RuntimeConfig.local?(mailer_env)
end
