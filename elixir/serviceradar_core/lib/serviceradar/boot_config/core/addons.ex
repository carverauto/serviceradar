defmodule ServiceRadar.BootConfig.Core.Addons do
  @moduledoc false

  import Config

  alias Geolix.Adapter.MMDB2
  alias ServiceRadar.Edge.RemoteAccessSSHCACommandSigner

  def configure do
    # OTEL collector native add-on package — signed artifact refs for the package seeder.
    # native-addons.yml emits per-arch object_key/sha256/signature refs in its import index;
    # deployments pass them here (as JSON) + the published version so
    # OtelCollectorAddonPackageSeeder can approve an assignable package. Without artifacts the
    # seeder stages the manifest version (visible, not assignable); version/oci refs are only
    # set when their env vars are present (version otherwise defaults to the in-image manifest).

    netprobe_addon_artifacts =
      case System.get_env("SERVICERADAR_NETPROBE_ADDON_ARTIFACTS") do
        json when is_binary(json) and json != "" ->
          case Jason.decode(json) do
            {:ok, %{} = map} -> map
            _ -> %{}
          end

        _ ->
          %{}
      end

    netprobe_addon_config = [artifacts: netprobe_addon_artifacts]

    netprobe_addon_config =
      case System.get_env("SERVICERADAR_NETPROBE_ADDON_VERSION") do
        v when is_binary(v) and v != "" -> Keyword.put(netprobe_addon_config, :version, v)
        _ -> netprobe_addon_config
      end

    netprobe_addon_config =
      case System.get_env("SERVICERADAR_NETPROBE_ADDON_OCI_REF") do
        v when is_binary(v) and v != "" -> Keyword.put(netprobe_addon_config, :source_oci_ref, v)
        _ -> netprobe_addon_config
      end

    netprobe_addon_config =
      case System.get_env("SERVICERADAR_NETPROBE_ADDON_OCI_DIGEST") do
        v when is_binary(v) and v != "" ->
          Keyword.put(netprobe_addon_config, :source_oci_digest, v)

        _ ->
          netprobe_addon_config
      end

    otel_collector_addon_artifacts =
      case System.get_env("SERVICERADAR_OTEL_COLLECTOR_ADDON_ARTIFACTS") do
        json when is_binary(json) and json != "" ->
          case Jason.decode(json) do
            {:ok, %{} = map} -> map
            _ -> %{}
          end

        _ ->
          %{}
      end

    otel_collector_addon_config = [artifacts: otel_collector_addon_artifacts]

    otel_collector_addon_config =
      case System.get_env("SERVICERADAR_OTEL_COLLECTOR_ADDON_VERSION") do
        v when is_binary(v) and v != "" -> Keyword.put(otel_collector_addon_config, :version, v)
        _ -> otel_collector_addon_config
      end

    otel_collector_addon_config =
      case System.get_env("SERVICERADAR_OTEL_COLLECTOR_ADDON_OCI_REF") do
        v when is_binary(v) and v != "" ->
          Keyword.put(otel_collector_addon_config, :source_oci_ref, v)

        _ ->
          otel_collector_addon_config
      end

    otel_collector_addon_config =
      case System.get_env("SERVICERADAR_OTEL_COLLECTOR_ADDON_OCI_DIGEST") do
        v when is_binary(v) and v != "" ->
          Keyword.put(otel_collector_addon_config, :source_oci_digest, v)

        _ ->
          otel_collector_addon_config
      end

    # GeoLite2 MMDB configuration (all environments)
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

    remote_access_ssh_certificate_policy =
      case System.get_env("SERVICERADAR_REMOTE_ACCESS_SSH_CERTIFICATE_POLICY_JSON") do
        nil ->
          case System.get_env("SERVICERADAR_REMOTE_ACCESS_SSH_CERTIFICATE_POLICY_FILE") do
            nil -> %{}
            "" -> %{}
            path -> path |> File.read!() |> Jason.decode!()
          end

        "" ->
          %{}

        raw ->
          Jason.decode!(raw)
      end

    remote_access_ssh_ca_signer_enabled =
      System.get_env("SERVICERADAR_REMOTE_ACCESS_SSH_CA_SIGNER_ENABLED", "false") in ~w(true 1 yes)

    remote_access_desktop_rdp_enabled =
      System.get_env("SERVICERADAR_REMOTE_ACCESS_DESKTOP_RDP_ENABLED", "false") in ~w(true 1 yes)

    remote_access_ssh_ca_signer_args =
      case System.get_env("SERVICERADAR_REMOTE_ACCESS_SSH_CA_SIGNER_ARGS_JSON") do
        nil ->
          []

        "" ->
          []

        raw ->
          case Jason.decode!(raw) do
            values when is_list(values) -> Enum.filter(values, &is_binary/1)
            _other -> []
          end
      end

    workload_identity_addon_artifacts =
      case System.get_env("SERVICERADAR_WORKLOAD_IDENTITY_ADDON_ARTIFACTS") do
        json when is_binary(json) and json != "" ->
          case Jason.decode(json) do
            {:ok, %{} = map} -> map
            _ -> %{}
          end

        _ ->
          %{}
      end

    workload_identity_addon_config = [artifacts: workload_identity_addon_artifacts]

    workload_identity_addon_config =
      case System.get_env("SERVICERADAR_WORKLOAD_IDENTITY_ADDON_VERSION") do
        v when is_binary(v) and v != "" ->
          Keyword.put(workload_identity_addon_config, :version, v)

        _ ->
          workload_identity_addon_config
      end

    workload_identity_addon_config =
      case System.get_env("SERVICERADAR_WORKLOAD_IDENTITY_ADDON_OCI_REF") do
        v when is_binary(v) and v != "" ->
          Keyword.put(workload_identity_addon_config, :source_oci_ref, v)

        _ ->
          workload_identity_addon_config
      end

    workload_identity_addon_config =
      case System.get_env("SERVICERADAR_WORKLOAD_IDENTITY_ADDON_OCI_DIGEST") do
        v when is_binary(v) and v != "" ->
          Keyword.put(workload_identity_addon_config, :source_oci_digest, v)

        _ ->
          workload_identity_addon_config
      end

    endpoint_inventory_addon_artifacts =
      case System.get_env("SERVICERADAR_ENDPOINT_INVENTORY_ADDON_ARTIFACTS") do
        json when is_binary(json) and json != "" ->
          case Jason.decode(json) do
            {:ok, %{} = map} -> map
            _ -> %{}
          end

        _ ->
          %{}
      end

    endpoint_inventory_addon_config = [artifacts: endpoint_inventory_addon_artifacts]

    endpoint_inventory_addon_config =
      case System.get_env("SERVICERADAR_ENDPOINT_INVENTORY_ADDON_VERSION") do
        v when is_binary(v) and v != "" ->
          Keyword.put(endpoint_inventory_addon_config, :version, v)

        _ ->
          endpoint_inventory_addon_config
      end

    endpoint_inventory_addon_config =
      case System.get_env("SERVICERADAR_ENDPOINT_INVENTORY_ADDON_OCI_REF") do
        v when is_binary(v) and v != "" ->
          Keyword.put(endpoint_inventory_addon_config, :source_oci_ref, v)

        _ ->
          endpoint_inventory_addon_config
      end

    endpoint_inventory_addon_config =
      case System.get_env("SERVICERADAR_ENDPOINT_INVENTORY_ADDON_OCI_DIGEST") do
        v when is_binary(v) and v != "" ->
          Keyword.put(endpoint_inventory_addon_config, :source_oci_digest, v)

        _ ->
          endpoint_inventory_addon_config
      end

    geolite_dbs = base_geolite_dbs ++ city_geolite_dbs ++ ipinfo_dbs

    config :geolix, databases: ServiceRadar.Observability.GeoIP.present_databases(geolite_dbs)

    # The file-based edge issuer key of releases before the key moved into CNPG. Core imports its
    # seed once, on the first boot that finds no stored key (ServiceRadar.Edge.IssuerKey), so
    # signatures made with it keep verifying. Never read again once a key is stored.
    config :serviceradar_core,
           :edge_issuer_key_import_file,
           System.get_env("SERVICERADAR_EDGE_ISSUER_KEY_FILE")

    config :serviceradar_core,
           :endpoint_inventory_native_addon_package,
           endpoint_inventory_addon_config

    config :serviceradar_core, :geolite_databases, geolite_dbs
    config :serviceradar_core, :netprobe_native_addon_package, netprobe_addon_config
    config :serviceradar_core, :otel_collector_native_addon_package, otel_collector_addon_config

    config :serviceradar_core,
           :workload_identity_native_addon_package,
           workload_identity_addon_config

    config :serviceradar_core,
      # AshCloak encryption key (required for PII encryption)
      geolite_mmdb_dir: geolite_dir,
      egress_proxy: ServiceRadar.HTTP.EgressProxy.from_env()

    if is_map(remote_access_ssh_certificate_policy) and
         map_size(remote_access_ssh_certificate_policy) > 0 do
      config :serviceradar_core,
        remote_access_ssh_certificate_policy: remote_access_ssh_certificate_policy
    end

    config :serviceradar_core,
      remote_access_desktop_rdp_enabled: remote_access_desktop_rdp_enabled

    if remote_access_ssh_ca_signer_enabled do
      signer_command =
        System.get_env(
          "SERVICERADAR_REMOTE_ACCESS_SSH_CA_SIGNER_COMMAND",
          "serviceradar-sshca-signer"
        )

      signer_ca_key_id = System.get_env("SERVICERADAR_REMOTE_ACCESS_SSH_CA_KEY_ID")

      config :serviceradar_core, RemoteAccessSSHCACommandSigner,
        command: signer_command,
        args: remote_access_ssh_ca_signer_args,
        ca_key_id: signer_ca_key_id

      config :serviceradar_core, ServiceRadar.Edge.RemoteAccessSSHCertificates,
        signer: RemoteAccessSSHCACommandSigner
    end
  end
end
