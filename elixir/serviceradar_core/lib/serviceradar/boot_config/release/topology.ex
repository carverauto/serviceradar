defmodule ServiceRadar.BootConfig.Release.Topology do
  @moduledoc false

  import Config

  alias Geolix.Adapter.MMDB2
  alias ServiceRadar.BootConfig.Env

  def configure(otel_endpoint) do
    if otel_endpoint do
      ssl_opts = ServiceRadar.Telemetry.OtelSetup.ssl_options()
      otel_rpc_timeout_ms = Env.integer("OTEL_EXPORTER_OTLP_TIMEOUT_MS", 30_000)
      otel_retry_max_attempts = Env.integer("OTEL_EXPORTER_OTLP_RETRY_MAX_ATTEMPTS", 3)
      otel_retry_base_delay_ms = Env.integer("OTEL_EXPORTER_OTLP_RETRY_BASE_DELAY_MS", 500)
      otel_retry_max_delay_ms = Env.integer("OTEL_EXPORTER_OTLP_RETRY_MAX_DELAY_MS", 10_000)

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

    cluster_enabled
  end
end
