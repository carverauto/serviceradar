defmodule ServiceRadarWebNG.Edge.CollectorBundleGenerator do
  @moduledoc """
  Generates downloadable installation bundles for collector edge components.

  A bundle for an installed collector can include the following files.
  - Scoped NATS credentials for the collector
  - mTLS certificates for host-installed collectors, when the package has them
  - Collector configuration files
  - Update or deploy script for the target runtime

  ## Bundle Structure

      collector-package-<id>/
      ├── creds/
      │   └── nats.creds           # NATS account credentials
      ├── certs/                   # omitted entirely when the package has no TLS material
      │   ├── collector.pem        # TLS certificate
      │   ├── collector-key.pem    # TLS private key
      │   └── ca-chain.pem         # CA certificate chain
      ├── config/
      │   ├── <collector>.toml     # Primary configuration (or .json)
      │   └── log-collector.toml   # Launcher for Flowgger or OTEL only
      ├── update.sh                # Script to copy files and restart service
      └── README.md                # Installation instructions

  `update.sh` installs `certs/` when the bundle includes all three certificate
  files. When a package has no TLS material, `create_tarball/4` omits `certs/`
  and `update.sh` requires `/etc/serviceradar/certs/{collector.pem,collector-key.pem,ca-chain.pem}`
  to be provisioned on the host before stopping the service or installing
  configuration. Partial TLS certificate sets are rejected during generation.

  Falcosidekick is the Kubernetes exception: its bundle ships Helm values and
  a deploy script, and it expects the cluster-wide `serviceradar-runtime-certs`
  secret to already exist instead of bundling a second certificate set.

  ## Prerequisites

  Collectors must be installed via platform packages (deb/rpm) before using this bundle.
  The bundle only updates credentials, certificates, and configuration.

  ## Edge Site Integration

  When a collector is assigned to an edge site (via `edge_site_id`), the generated
  configuration uses the local NATS leaf URL instead of the upstream NATS URL. This
  enables:
  - Low-latency local message delivery
  - WAN resilience (collectors buffer locally when upstream is down)
  - Simplified network topology (only leaf -> upstream connection needed)
  """

  alias ServiceRadar.Edge.CollectorPackage
  alias ServiceRadarWebNG.Edge.CollectorBundleGenerator.BundleFiles
  alias ServiceRadarWebNG.Edge.CollectorBundleGenerator.Configuration
  alias ServiceRadarWebNG.Edge.CollectorBundleGenerator.NatsConnection
  alias ServiceRadarWebNG.Shell
  alias ServiceRadarWebNG.TempArchive
  alias ServiceRadarWebNG.Web.EndpointConfig

  Module.register_attribute(__MODULE__, :sobelow_skip, accumulate: true)

  @doc """
  Creates a tarball bundle for the given collector package.

  ## Parameters

    * `package` - The CollectorPackage struct. Nil TLS PEM fields are left out of the tarball.
    * `nats_creds` - Plaintext NATS credentials (AshCloak decrypts the field when it is loaded)
    * `tls_key_pem` - Plaintext TLS private key, or nil when the package has none
    * `opts` - Additional options:
      * `:nats_url` - NATS server URL (default: from config)

  ## Returns

    * `{:ok, tarball_binary}` - The gzipped tarball as binary
    * `{:error, reason}` - If bundle creation fails
  """
  @spec create_tarball(CollectorPackage.t(), String.t(), String.t() | nil, keyword()) ::
          {:ok, binary()} | {:error, term()}
  def create_tarball(package, nats_creds, tls_key_pem, opts \\ []) do
    with {:ok, files} <- bundle_files(package, nats_creds, tls_key_pem, opts) do
      dir = "collector-package-#{short_id(package.id)}"

      files
      |> Enum.map(fn {file, content} ->
        mode = if file in ["update.sh", "deploy.sh"], do: 0o700, else: 0o600
        {"#{dir}/#{file}", content, mode}
      end)
      |> create_tar_gz()
    end
  end

  @doc "Relative paths and file contents shared by the download API and tarball."
  def bundle_files(package, nats_creds, tls_key_pem, opts \\ [])
  def bundle_files(%{collector_type: :bmp}, _, _, _), do: {:error, :managed_enrollment_required}

  def bundle_files(%{collector_type: :falcosidekick} = package, nats_creds, _key, opts) do
    # Falcosidekick deploys via Helm with the shared in-cluster runtime certificates.
    {:ok,
     [
       {"creds/nats.creds", nats_creds},
       {Configuration.filename(package), Configuration.render(package, opts)},
       {"deploy.sh", BundleFiles.generate_falcosidekick_deploy_script(package)},
       {"README.md", BundleFiles.generate_readme(package)}
     ]}
  end

  def bundle_files(package, nats_creds, tls_key_pem, opts) do
    with {:ok, certs} <- tls_bundle_files(package, tls_key_pem) do
      configs = for {name, content} <- Configuration.download_files(package, opts), do: {"config/#{name}", content}

      files = [
        {"creds/nats.creds", nats_creds},
        {"update.sh", BundleFiles.generate_update_script(package)},
        {"README.md", BundleFiles.generate_readme(package, tls_key_pem)}
      ]

      {:ok, files ++ certs ++ configs}
    end
  end

  defp tls_bundle_files(package, tls_key_pem) do
    entries = [
      {"certs/collector.pem", non_blank(package.tls_cert_pem)},
      {"certs/collector-key.pem", non_blank(tls_key_pem)},
      {"certs/ca-chain.pem", non_blank(package.ca_chain_pem)}
    ]

    case Enum.count(entries, fn {_path, content} -> not is_nil(content) end) do
      0 -> {:ok, []}
      3 -> {:ok, entries}
      _ -> {:error, :incomplete_tls_certificates}
    end
  end

  defp non_blank(value) when is_binary(value) do
    if String.trim(value) == "", do: nil, else: value
  end

  defp non_blank(_), do: nil

  @doc """
  Returns the bundle filename for a collector package.
  """
  @spec bundle_filename(CollectorPackage.t()) :: String.t()
  def bundle_filename(package) do
    "collector-package-#{short_id(package.id)}.tar.gz"
  end

  @doc """
  Generates a one-liner install command for updating an existing collector.
  """
  @spec update_command(CollectorPackage.t(), String.t(), keyword()) :: String.t()
  def update_command(package, _download_token, opts \\ [])

  def update_command(%{collector_type: :falcosidekick} = package, _download_token, opts) do
    base_url = Keyword.get_lazy(opts, :base_url, &default_base_url/0)
    bundle_url = "#{base_url}/api/collectors/#{package.id}/bundle"

    String.trim(
      """
      SR_TOKEN="${SERVICERADAR_DOWNLOAD_TOKEN:-}"; if [ -z "$SR_TOKEN" ]; then read -rsp "Download token: " SR_TOKEN; echo; fi; \\
      curl -fsSL -X POST -H "x-serviceradar-download-token: ${SR_TOKEN}" #{Shell.literal(bundle_url)} | tar xzf - && \\
      cd collector-package-#{short_id(package.id)} && \\
      ./deploy.sh
      """

      # Private functions
    )
  end

  def update_command(package, _download_token, opts) do
    base_url = Keyword.get_lazy(opts, :base_url, &default_base_url/0)
    bundle_url = "#{base_url}/api/collectors/#{package.id}/bundle"

    String.trim("""
    SR_TOKEN="${SERVICERADAR_DOWNLOAD_TOKEN:-}"; if [ -z "$SR_TOKEN" ]; then read -rsp "Download token: " SR_TOKEN; echo; fi; \\
    SR_CERTS=$(sudo sh -c #{Shell.literal(host_certificate_check())}) && \\
    curl -fsSL -X POST -H "x-serviceradar-download-token: ${SR_TOKEN}" \\
      -H "x-serviceradar-host-certs: ${SR_CERTS}" #{Shell.literal(bundle_url)} | tar xzf - && \\
    cd collector-package-#{short_id(package.id)} && \\
    sudo ./update.sh
    """)
  end

  # Check as the updater's user so restricted certificate directories are visible.
  defp host_certificate_check do
    String.trim("""
    state=absent; ready=0; \
    for name in collector.pem collector-key.pem ca-chain.pem; do \
    file="/etc/serviceradar/certs/$name"; \
    if [ -e "$file" ] || [ -L "$file" ]; then state=partial; fi; \
    if [ -f "$file" ] && [ -s "$file" ]; then ready=$((ready + 1)); fi; \
    done; \
    if [ "$ready" -eq 3 ]; then state=complete; fi; \
    echo "$state"
    """)
  end

  defp short_id(id) when is_binary(id), do: String.slice(id, 0, 8)

  defdelegate managed_configuration(package, component, local_leaf_binding), to: Configuration

  defdelegate get_nats_url(package, opts \\ []), to: NatsConnection

  defdelegate edge_site_deployment?(package), to: NatsConnection

  @sobelow_skip ["Traversal.FileModule"]
  defp create_tar_gz(files) do
    TempArchive.create_tar_gz("serviceradar-collector-bundle", files)
  end

  defp default_base_url do
    EndpointConfig.base_url()
  end
end
