defmodule ServiceRadar.BootConfig.Core.Topology do
  @moduledoc false

  import Config

  alias Cluster.Strategy.DNSPoll
  alias Cluster.Strategy.Kubernetes.DNS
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

  def configure(platform_sync_component_id, spiffe_bundle_path) do
    # Cluster configuration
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
            kubernetes_selector = System.get_env("KUBERNETES_SELECTOR", "app=serviceradar-core")

            kubernetes_node_basename =
              System.get_env("KUBERNETES_NODE_BASENAME", "serviceradar_core")

            web_service =
              System.get_env("CLUSTER_WEB_SERVICE", "serviceradar-web-ng-headless")

            web_node_basename =
              System.get_env("CLUSTER_WEB_NODE_BASENAME", "serviceradar_web_ng")

            gateway_service =
              System.get_env("CLUSTER_GATEWAY_SERVICE", "serviceradar-agent-gateway-headless")

            gateway_node_basename =
              System.get_env("CLUSTER_GATEWAY_NODE_BASENAME", "serviceradar_agent_gateway")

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
              ],
              serviceradar_web: [
                strategy: DNS,
                config: [
                  service: web_service,
                  application_name: web_node_basename,
                  namespace: namespace,
                  polling_interval: 5_000
                ]
              ],
              serviceradar_gateway: [
                strategy: DNS,
                config: [
                  service: gateway_service,
                  application_name: gateway_node_basename,
                  namespace: namespace,
                  polling_interval: 5_000
                ]
              ]
            ]

          "dns" ->
            dns_query =
              get_in(hosted_cluster_contract, ["core", "dns_query"]) ||
                System.get_env("CLUSTER_DNS_QUERY", "")

            node_basename =
              get_in(hosted_cluster_contract, ["core", "node_basename"]) ||
                System.get_env("CLUSTER_NODE_BASENAME", "serviceradar_core")

            web_dns_query =
              get_in(hosted_cluster_contract, ["core", "web_dns_query"]) ||
                System.get_env("CLUSTER_WEB_DNS_QUERY", "")

            web_node_basename =
              get_in(hosted_cluster_contract, ["core", "web_node_basename"]) ||
                System.get_env("CLUSTER_WEB_NODE_BASENAME", "serviceradar_web_ng")

            gateway_dns_query =
              get_in(hosted_cluster_contract, ["core", "gateway_dns_query"]) ||
                System.get_env("CLUSTER_GATEWAY_DNS_QUERY", "")

            gateway_node_basename =
              get_in(hosted_cluster_contract, ["core", "gateway_node_basename"]) ||
                System.get_env("CLUSTER_GATEWAY_NODE_BASENAME", "serviceradar_agent_gateway")

            maybe_add_dns_topology = fn current_topologies, name, query, basename ->
              if query in [nil, ""] do
                current_topologies
              else
                current_topologies ++
                  [
                    {name,
                     [
                       strategy: DNSPoll,
                       config: [
                         polling_interval: 5_000,
                         query: query,
                         node_basename: basename
                       ]
                     ]}
                  ]
              end
            end

            []
            |> maybe_add_dns_topology.(:serviceradar, dns_query, node_basename)
            |> maybe_add_dns_topology.(:serviceradar_web, web_dns_query, web_node_basename)
            |> maybe_add_dns_topology.(
              :serviceradar_gateway,
              gateway_dns_query,
              gateway_node_basename
            )

          "epmd" ->
            hosts_str = System.get_env("CLUSTER_HOSTS", "")

            # libcluster's Epmd strategy requires node-NAME atoms, and deployment-specific
            # hostnames have no pre-known whitelist, so `String.to_existing_atom` is not an
            # option here. CLUSTER_HOSTS is trusted operator config, but bound the atom
            # creation regardless: drop blanks/dupes and cap the count so a malformed env
            # var can never grow the atom table without bound.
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

    otx_env = fn env_name ->
      case System.get_env(env_name) do
        nil -> nil
        "" -> nil
        value -> value
      end
    end

    otx_provider_config =
      %{
        "modified_since" => otx_env.("SERVICERADAR_OTX_MODIFIED_SINCE"),
        "limit" => Env.integer("SERVICERADAR_OTX_PAGE_SIZE", nil),
        "page" => Env.integer("SERVICERADAR_OTX_PAGE", nil),
        "timeout_ms" => Env.integer("SERVICERADAR_OTX_TIMEOUT_MS", nil),
        "max_retries" => Env.integer("SERVICERADAR_OTX_MAX_RETRIES", nil),
        "backoff_ms" => Env.integer("SERVICERADAR_OTX_BACKOFF_MS", nil)
      }
      |> Enum.reject(fn {_key, value} -> is_nil(value) end)
      |> Map.new()

    if otx_provider_config != %{} do
      config :serviceradar_core, ServiceRadar.Observability.ThreatIntelOTXSyncWorker,
        provider_config: otx_provider_config,
        plugin_id: "alienvault-otx-core",
        partition: System.get_env("SERVICERADAR_OTX_PARTITION", "default")
    end

    otx_raw_storage =
      case System.get_env("SERVICERADAR_OTX_RAW_STORAGE", "file") do
        "memory" -> :memory
        _ -> :file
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
    # relay starts). Unset or blank means 1 GiB; an invalid value fails boot
    # naming the variable.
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

    # Notification firehose stream size and replica count (a discard-old buffer,
    # reconciled on the first publish per node). Unset or blank means 1 GiB / R3;
    # an invalid value fails boot naming the variable.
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

    config :serviceradar_core, :platform_sync_component_id, platform_sync_component_id

    config :serviceradar_core, :spiffe,
      mode: :filesystem,
      trust_domain: System.get_env("SPIFFE_TRUST_DOMAIN", "serviceradar.local"),
      cert_dir: System.get_env("SPIFFE_CERT_DIR", "/etc/serviceradar/certs"),
      trust_bundle_path: spiffe_bundle_path

    config :serviceradar_core,
      control_repo_enabled: System.get_env("CONTROL_REPO_ENABLED", "true") in ~w(true 1 yes)

    config :serviceradar_core,
      dgraph_url: System.get_env("DGRAPH_URL"),
      dgraph_host: System.get_env("DGRAPH_HOST"),
      dgraph_port: Env.integer("DGRAPH_PORT", 9080),
      dgraph_tls_mode: System.get_env("DGRAPH_TLS_MODE", "disable")

    if topologies != [] do
      config :libcluster, topologies: topologies
    end

    cluster_enabled
  end
end
