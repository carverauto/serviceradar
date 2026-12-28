defmodule ServiceRadarWebNG.Edge.CollectorBundleGenerator.BundleFiles do
  @moduledoc false

  alias ServiceRadar.Edge.EdgeSite
  alias ServiceRadarWebNG.Edge.CollectorBundleGenerator.Configuration
  alias ServiceRadarWebNG.Edge.CollectorBundleGenerator.NatsConnection
  alias ServiceRadarWebNG.Edge.EnrollmentToken
  alias ServiceRadarWebNG.Shell

  def generate_falcosidekick_deploy_script(package) do
    namespace =
      get_in(package.config_overrides || %{}, ["namespace"]) || "demo"

    release_name =
      get_in(package.config_overrides || %{}, ["release_name"]) || "falcosidekick-nats-auth"

    """
    #!/bin/bash
    # ServiceRadar Falcosidekick Deploy Script
    # Package ID: #{package.id}
    # Generated: #{DateTime.to_iso8601(DateTime.utc_now())}
    #
    # Verifies the shared runtime cert secret exists, then deploys/upgrades
    # Falcosidekick via Helm with the generated values file.

    set -e

    SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
    NAMESPACE=#{Shell.literal(namespace)}
    RELEASE=#{Shell.literal(release_name)}
    SECRET_NAME="serviceradar-runtime-certs"

    echo "ServiceRadar Falcosidekick Deploy"
    echo "=================================="
    echo "Namespace:  $NAMESPACE"
    echo "Release:    $RELEASE"
    echo ""

    # Ensure helm repo is available
    if ! helm repo list 2>/dev/null | grep -q falcosecurity; then
        echo "Adding falcosecurity Helm repo..."
        helm repo add falcosecurity https://falcosecurity.github.io/charts
    fi
    helm repo update falcosecurity

    # Create namespace if needed
    kubectl create namespace "$NAMESPACE" --dry-run=client -o yaml | kubectl apply -f -

    if ! kubectl get secret "$SECRET_NAME" --namespace "$NAMESPACE" >/dev/null 2>&1; then
        echo "Error: required secret $SECRET_NAME was not found in namespace $NAMESPACE."
        echo "Install or upgrade the ServiceRadar chart in that namespace first so the"
        echo "shared runtime cert bundle exists before deploying Falcosidekick."
        exit 1
    fi

    # Deploy / upgrade Falcosidekick with the generated values
    echo "Deploying Falcosidekick..."
    helm upgrade --install "$RELEASE" falcosecurity/falcosidekick \\
        --namespace "$NAMESPACE" \\
        -f "$SCRIPT_DIR/falcosidekick.yaml"

    echo ""
    echo "Waiting for rollout..."
    kubectl -n "$NAMESPACE" rollout status "deploy/$RELEASE" --timeout=120s

    echo ""
    echo "Deploy complete!"
    echo ""
    echo "Verify:"
    echo "  kubectl -n $NAMESPACE logs deploy/$RELEASE --tail=20"
    echo ""
    echo "Expected output should include:"
    echo "  Enabled Outputs: [NATS OTLPMetrics]"
    echo "  NATS - Publish OK"
    """
  end

  def enrollment_command(package, core_url) do
    service = Configuration.service_name(package.collector_type)
    config_file = Configuration.filename(package)

    with {:ok, enroll} <- EnrollmentToken.cli_command(core_url, config_file) do
      {:ok, "#{unit_check_command(service)} && #{enroll} && sudo systemctl restart #{Shell.literal(service)}"}
    end
  end

  defp unit_check_command(service) do
    pattern = Shell.literal("^#{service}\\.service ")
    message = Shell.literal("Install the #{service} package first.")
    "(systemctl list-unit-files | grep #{pattern} >/dev/null || { echo #{message} >&2; exit 1; })"
  end

  def generate_update_script(package) do
    """
    #!/bin/bash
    # This bundle's single-use token was already redeemed at download.
    set -e

    SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
    SERVICE_NAME=#{Shell.literal(Configuration.service_name(package.collector_type))}

    if [ "$EUID" -ne 0 ]; then
        echo "Error: This script must be run as root (use sudo)" >&2
        exit 1
    fi

    if ! systemctl list-unit-files | grep -q "^$SERVICE_NAME\\.service "; then
        echo "Install the $SERVICE_NAME package first." >&2
        exit 1
    fi

    /usr/local/bin/srctl enroll --force --collector-bundle "$SCRIPT_DIR" --config-file #{Shell.literal(Configuration.filename(package))}
    systemctl restart "$SERVICE_NAME"
    """
  end

  def generate_readme(%{collector_type: :falcosidekick} = package) do
    namespace =
      get_in(package.config_overrides || %{}, ["namespace"]) || "demo"

    release_name =
      get_in(package.config_overrides || %{}, ["release_name"]) || "falcosidekick-nats-auth"

    """
    # ServiceRadar Falcosidekick Package

    **Collector Type:** falcosidekick
    **Package ID:** #{package.id}
    **Site:** #{package.site || "default"}
    **Created:** #{format_datetime(package.inserted_at)}

    ## Prerequisites

    1. A Kubernetes cluster with `kubectl` and `helm` configured
    2. Falco installed as a DaemonSet (namespace `falco`)
    3. The `falcosecurity` Helm repo:
       ```bash
       helm repo add falcosecurity https://falcosecurity.github.io/charts
       helm repo update
       ```

    ## Quick Start

    Run the deploy script — it verifies `serviceradar-runtime-certs` exists and runs `helm upgrade`:

    ```bash
    ./deploy.sh
    ```

    ## Manual Deploy

    ```bash
    # 1. Confirm the shared runtime cert secret exists
    kubectl get secret serviceradar-runtime-certs --namespace #{namespace}

    # 2. Deploy Falcosidekick
    helm upgrade --install #{release_name} falcosecurity/falcosidekick \\
      --namespace #{namespace} \\
      -f falcosidekick.yaml
    ```

    ## Contents

    - `creds/nats.creds` - NATS account credentials (for future .creds auth support)
    - `falcosidekick.yaml` - Helm values for Falcosidekick
    - `deploy.sh` - Automated deploy script (checks runtime secret + helm upgrade)

    ## Device Correlation

    The generated `falcosidekick.yaml` adds a `serviceradar.agent_id`
    templated field from `k8s.node.name` using the `agent-<node-name>`
    convention. ServiceRadar uses that agent ID to resolve promoted Falco
    Detection Finding events back to inventory devices. If your agent IDs use a
    different convention, edit `config.templatedfields.serviceradar.agent_id`
    before deploying.

    ## Configure Falco to Forward Events

    Falco must have HTTP output enabled and pointed at Falcosidekick:

    ```bash
    helm upgrade -n falco falco falcosecurity/falco \\
      --reuse-values \\
      --set falco.json_output=true \\
      --set falco.http_output.enabled=true \\
      --set-string falco.http_output.url=http://#{release_name}.#{namespace}.svc.cluster.local:2801/
    ```

    ## Verify

    ```bash
    # Check Falcosidekick logs
    kubectl -n #{namespace} logs deploy/#{release_name} --tail=20

    # Expected: "Enabled Outputs: [NATS OTLPMetrics]"
    # Expected: "NATS - Publish OK"

    # Subscribe to Falco events
    kubectl -n #{namespace} exec deploy/serviceradar-tools -- \\
      nats --context serviceradar sub 'falco.>'
    ```

    ## Security Notes

    - Falcosidekick reuses the cluster's `serviceradar-runtime-certs` secret
    - mTLS authenticates Falcosidekick to the NATS cluster
    - All messages are scoped to this deployment's account
    - Events publish to `falco.<priority>.<rule>` subjects

    ## Support

    Documentation: https://docs.serviceradar.cloud
    Issues: https://github.com/carverauto/serviceradar/issues
    """
  end

  def generate_readme(package, tls_key_pem) do
    collector_type = to_string(package.collector_type)
    service = Configuration.service_name(package.collector_type)
    {:ok, enroll_cmd} = enrollment_command(package, :prompt)
    config_files = Enum.map_join(Configuration.filenames(package), "\n", &"- `config/#{&1}` - Collector configuration")
    cert_contents = readme_cert_contents(package, tls_key_pem)

    port_info =
      case package.collector_type do
        :flowgger -> "514 (TCP/UDP)"
        :trapd -> "162 (UDP)"
        :netflow -> "2055 (UDP)"
        :sflow -> "6343 (UDP)"
        :otel -> "4317 (gRPC), 4318 (HTTP)"
      end

    edge_site_section = generate_edge_site_section(package)

    """
    # ServiceRadar Collector Package

    **Collector Type:** #{collector_type}
    **Package ID:** #{package.id}
    **Site:** #{package.site || "default"}
    **Created:** #{format_datetime(package.inserted_at)}
    #{edge_site_section}
    ## Prerequisites

    Install the collector package. Use the current `srctl` from your
    ServiceRadar agent or the standalone `serviceradar-cli` package.
    If the agent is already installed, update it to get the latest `srctl`.

    ```bash
    # Debian/Ubuntu
    sudo apt install #{service}

    # RHEL/CentOS
    sudo dnf install #{service}
    ```
    #{readme_cert_prerequisite(cert_contents)}
    ## Quick Start

    Downloading this bundle redeems its single-use token. Review and back up the
    installed configuration, private keys and NATS credentials. The update
    runs `srctl enroll --force` on this directory and restarts the service
    after a successful installation.

    ```bash
    sudo ./update.sh
    ```

    For a separate installation with a fresh token, obtain the deployment's
    trusted onboarding public key from its operator. Use the HTTPS Core API
    URL for that deployment. Only use `--force` to replace files you have backed up.

    ```bash
    (
      read -r -p "Core API URL (https) " core_url || exit 1
      read -r -p "Trusted onboarding public key (base64) " onboarding_key || exit 1
      read -r -s -p "Single-use enrollment token " SR_TOKEN || exit 1
      echo
      #{enroll_cmd}
    )
    ```

    ## Contents

    - `creds/nats.creds` - NATS credentials installed at `#{NatsConnection.credentials_path()}`
    #{cert_contents}#{config_files}
    - `update.sh` - Installs this bundle with srctl and restarts the collector

    ## Network Ports

    This collector listens on: #{port_info}

    ## Security Notes

    #{readme_security_notes(tls_key_pem, cert_contents)}
    ## Troubleshooting

    Check collector status and logs:

    ```bash
    # Service status
    systemctl status #{service}

    # View logs
    journalctl -u #{service} -f
    ```

    ## Support

    Documentation: https://docs.serviceradar.cloud
    Issues: https://github.com/carverauto/serviceradar/issues
    """
  end

  # create_tarball/4 drops nil entries, so the README lists a cert file only
  # when that entry is present.
  defp readme_cert_contents(package, tls_key_pem) do
    lines =
      Enum.reject(
        [
          bundle_readme_line(package.tls_cert_pem, "- `certs/collector.pem` - TLS certificate"),
          bundle_readme_line(
            tls_key_pem,
            "- `certs/collector-key.pem` - TLS private key (keep secure!)"
          ),
          bundle_readme_line(package.ca_chain_pem, "- `certs/ca-chain.pem` - CA certificate chain")
        ],
        &is_nil/1
      )

    case lines do
      [] -> ""
      _ -> Enum.join(lines, "\n") <> "\n"
    end
  end

  defp bundle_readme_line(content, line) when is_binary(content) do
    if String.trim(content) == "", do: nil, else: line
  end

  defp bundle_readme_line(_content, _line), do: nil

  defp readme_cert_prerequisite("") do
    """

    This bundle does not include TLS certificates. Provision the host mTLS files at
    `/etc/serviceradar/certs/collector.pem`, `/etc/serviceradar/certs/collector-key.pem`,
    and `/etc/serviceradar/certs/ca-chain.pem` before enrolling or running `sudo ./update.sh`.
    """
  end

  defp readme_cert_prerequisite(_cert_contents), do: ""

  defp readme_security_notes(tls_key_pem, cert_contents) do
    credential_line =
      if is_nil(tls_key_pem) do
        "- NATS credentials should be kept secure (mode 600)"
      else
        "- The private key and NATS credentials should be kept secure (mode 600)"
      end

    lines = [
      credential_line,
      "- Credentials authenticate this collector to your NATS account",
      "- All messages are scoped to this deployment's account",
      "- mTLS ensures encrypted, authenticated communication"
    ]

    lines =
      if cert_contents == "" do
        lines ++
          [
            "- Host-provisioned mTLS certificates in /etc/serviceradar/certs/ are required before running update.sh"
          ]
      else
        lines
      end

    Enum.join(lines, "\n") <> "\n"
  end

  defp generate_edge_site_section(%{edge_site: %EdgeSite{} = site}) do
    """

    ## Edge Site Deployment

    This collector connects to a **local NATS leaf server** at your edge site.

    **Edge Site:** #{site.name}
    **NATS Leaf URL:** #{site.nats_leaf_url || "Not configured"}

    ### Benefits

    - **Low latency**: Messages are delivered locally before forwarding upstream
    - **WAN resilience**: Local buffering when upstream connection is down
    - **Simplified networking**: Only the leaf server needs outbound connectivity
    """
  end

  defp generate_edge_site_section(_package), do: ""

  defp format_datetime(nil), do: "N/A"
  defp format_datetime(%DateTime{} = dt), do: DateTime.to_iso8601(dt)

  defp format_datetime(%NaiveDateTime{} = dt) do
    dt |> DateTime.from_naive!("Etc/UTC") |> DateTime.to_iso8601()
  end
end
