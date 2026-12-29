package cli

import "fmt"

// ShowHelp displays the help message and exits.
func ShowHelp() {
	fmt.Print(`srctl: ServiceRadar command-line tool

The packaged serviceradar-cli symlink is a deprecated alias for srctl.
Put the JavaScript CLI ahead of that alias on PATH for companion commands.

Usage:
  srctl [options] [password]
  srctl update-config [options]
  srctl update-gateway [options]
  srctl generate-tls [options]
  srctl generate-jwt-keys [options]
  srctl devices snmp --instance <url> --uid <device UID> [--page N] [--json]
  srctl enroll [options]
  srctl collector <enroll|renew|render|create> [options]
  srctl sysmon profile <list|show|preview|create|update|delete> --instance <url> [options]
  srctl auth login [options]
  srctl auth status [options]
  srctl auth logout [options]
  srctl auth bcrypt-gen [options]

Commands:
  (default)        Generate bcrypt hash from password
  update-config    Update core.json with new admin password hash
  update-gateway    Manage service checks in gateway.json
  generate-tls     Generate mTLS certificates for ServiceRadar services
  generate-jwt-keys Generate RS256 keypair and update core.json
  devices snmp     Read stored device sensors via @carverauto/serviceradar-cli on PATH
  enroll           Enroll an agent or collector by token, extracted collector bundle, or gNMI pool options
  collector enroll Enroll a Kubernetes/Docker Compose collector via attested CSR, or render/enroll gNMI pool options
  collector renew  Renew an enrolled collector certificate before expiry via mTLS
  collector render Render gNMI collector pool bundles (hub or local-leaf, HA pair)
  collector create Create and render gNMI collector pool bundles via Core API
  sysmon profile   Manage Host Health profiles via the companion serviceradar-cli on PATH
  auth login       Authenticate via device-code flow (RFC 8628) and store the JWT
  auth status      Show stored logins without revealing tokens
  auth logout      Remove a stored login
  auth bcrypt-gen  Generate a bcrypt hash for the admin password
  edge package create  Issue a new onboarding package and emit the structured token
  edge package list    List onboarding packages with optional filters
  edge package show    Display detailed information for a package
  edge package download Download onboarding artifacts (tar.gz or JSON)
  edge package revoke  Revoke an onboarding package (alias: edge-package-revoke)
  edge package token   Emit a signed edgepkg-v3 token (alias: edge-package-token)
  edge package mtls    Issue an mTLS sysmon-osx package (alias for create with mTLS defaults)
  edge-package-download Download the onboarding archive for a package (tar.gz)
  edge-package-token    Emit a signed edgepkg-v3 onboarding token for ONBOARDING_TOKEN
  edge-package-revoke   Revoke an onboarding package and downstream entry

Options for bcrypt generation:
  -help         show this help message

Options for update-config:
  -file string        path to core.json config file
  -admin-hash string  bcrypt hash for admin user

Options for update-gateway:
  -file string        path to gateway.json config file
  -action string      action to perform: add or remove (default "add")
  -agent string       agent name in gateway.json (default "local-agent")
  -type string        service type (e.g., sysmon, snmp)
  -name string        service name (defaults to service type)
  -details string     service details (e.g., IP:port for grpc)
  -enable-all         enable all standard checkers

Options for generate-tls:
  -ip string          IP addresses for the certificates (comma-separated)
  -cert-dir string    where to store ServiceRadar certificates (default "/etc/serviceradar/certs")
  -add-ips            add IPs to existing certificates
  -non-interactive    run in non-interactive mode (use 127.0.0.1)

Examples:
  # Generate bcrypt hash
  srctl mypassword
  echo mypassword | srctl
  srctl  # launches TUI

  # Update core.json
  srctl update-config -file /etc/serviceradar/core.json -admin-hash '$2a$12$...'

  # Add a checker to gateway.json
  srctl update-gateway -file /etc/serviceradar/gateway.json -type sysmon
  
  # Remove a checker from gateway.json
  srctl update-gateway -file /etc/serviceradar/gateway.json -action remove -type sysmon
  
  # Enable all standard checkers
  srctl update-gateway -file /etc/serviceradar/gateway.json -enable-all

  # Generate mTLS certificates
  srctl generate-tls -ip 192.168.1.10,10.0.0.5
  srctl generate-tls --non-interactive
  srctl generate-tls --add-ips -ip 10.0.0.5

Options for generate-jwt-keys:
  -file string       path to core.json (default /etc/serviceradar/config/core.json)
  -kid string        key id to embed in JWT header (default auto-derived)
  -bits int          RSA key size in bits (default 2048)
  -force             overwrite existing RS256 keys if present

Options for enroll:
  -token string           Enrollment token (edgepkg-v3 or collectorpkg-v2)
  -collector-bundle dir   Extracted collector bundle (requires --config-file, excludes --token)
  -core-url string        HTTPS Core API base URL override (otherwise uses the signed token URL)
  -host-ip string         Override detected host IP (agent enrollment only)
  -config string          Agent config path (default /etc/serviceradar/agent.json)
  -config-dir string      Collector config directory (default /etc/serviceradar)
  -config-file string     Expected collector config filename (primary file for --collector-bundle)
  -cert-dir string        Certificate directory (default /etc/serviceradar/certs)
  -creds-dir string       Collector credentials directory (default /etc/serviceradar/creds)
  -force                  Replace existing configuration, certificates and credentials
  -ca-file string         CA bundle path for verifying the core API TLS cert
  --collector-type string Collector type (e.g., gnmi, gnmi-collector)
  --pool-id string        Collector pool identifier
  --replica-id string     Collector replica identifier (or prefix when --replicas > 1)
  --target-nats string    Target NATS topology: hub or local-leaf (default "hub")
  --edge-site string      Edge site ID or slug (required when --target-nats local-leaf)
  --nats-url string       Explicit NATS server URL override
  --ha-pair               Emit an active-active 2-replica HA pair (--replicas 2)
  --replicas int          Number of collector replicas in the pool (default 1)
  --desired-bucket string NATS KV desired-state bucket (default "serviceradar-gnmi-desired")
  --lease-bucket string   NATS KV 128-block lease bucket (default "gnmi_block_leases")
  --partition string      ServiceRadar partition identifier (default "default")
  --output string         Output format for gNMI enrollment: text, json, or env

Options for collector <enroll|render|create>:
  --collector-type string Collector type (default "gnmi")
  --pool-id string        Collector pool identifier
  --replica-id string     Collector replica identifier (or prefix when --replicas > 1)
  --target-nats string    Target NATS topology: hub or local-leaf (default "hub")
  --edge-site string      Edge site ID or slug (required when --target-nats local-leaf)
  --nats-url string       Explicit NATS server URL override
  --ha-pair               Emit an active-active 2-replica HA pair (--replicas 2)
  --replicas int          Number of collector replicas in the pool (default 1)
  --desired-bucket string NATS KV desired-state bucket (default "serviceradar-gnmi-desired")
  --lease-bucket string   NATS KV 128-block lease bucket (default "gnmi_block_leases")
  --config-dir string     Directory to write gnmi-collector.env / gnmi-collector.json bundles
  --output string         Output format: text, json, or env

Options for collector enroll:
  --mode string           Enrollment mode: kubernetes or token (env SERVICERADAR_ENROLL_MODE)
  --collector-type string Collector type: flow_collector, log_collector, trapd, bmp, gnmi, k8s_inventory, trivy_sidecar, falcosidekick (env SERVICERADAR_COLLECTOR_TYPE)
  --core-url string       HTTPS Core API base URL (env SERVICERADAR_CORE_URL)
  --ca-file string        CA bundle path (root.pem) for verifying Core TLS (env SERVICERADAR_CA_FILE)
  --token-file string     Projected ServiceAccount or bootstrap token file (env SERVICERADAR_ENROLL_TOKEN_FILE)
  --token string          Bootstrap token for token mode (env SERVICERADAR_ENROLL_TOKEN)
  --output-dir string     Output directory for keypair and certs (default /var/run/serviceradar/certs, env SERVICERADAR_CERT_DIR)
  --cert-name string      Certificate file base name (default --collector-type, env SERVICERADAR_CERT_NAME)
  --instance-id string    Instance ID / pod UID (env POD_UID, SERVICERADAR_INSTANCE_ID)
  --workload-name string  Workload / pod name (env POD_NAME, HOSTNAME)
  --namespace string      Kubernetes namespace (env POD_NAMESPACE)
  --node-name string      Kubernetes node name (env NODE_NAME)
  --image-digest string   Container image digest (env SERVICERADAR_IMAGE_DIGEST)
  --max-wait duration     Maximum wait time retrying transient errors (default 5m)
  --skip-if-valid         Skip enrollment if an existing cert has >1/3 lifetime remaining

Options for collector renew:
  --core-url string       HTTPS Core API base URL (env SERVICERADAR_CORE_URL)
  --ca-file string        CA bundle path (root.pem) for verifying Core TLS (env SERVICERADAR_CA_FILE)
  --cert-dir string       Directory containing current certificate and private key (alias --output-dir, default /var/run/serviceradar/certs)
  --cert-name string      Certificate file base name (default --collector-type, env SERVICERADAR_CERT_NAME)
  --collector-type string Collector type fallback for --cert-name and CSR subject (env SERVICERADAR_COLLECTOR_TYPE)
  --token-file string     Optional projected ServiceAccount token file sent on renewal (env SERVICERADAR_ENROLL_TOKEN_FILE)
  --instance-id string    Instance ID (env POD_UID, SERVICERADAR_INSTANCE_ID; defaults to .instance-id)
  --check-interval dur    Optional max sleep between cert checks (default 0: sleep until 2/3 lifetime)
  --reload-pid-file path  Optional PID file to signal after swapping the cert and key
  --reload-signal string  Signal to send to --reload-pid-file (default SIGHUP)

Options for edge-package-download:
  -core-url string        Core API base URL (default http://localhost:8090)
  -api-key string         API key used to authenticate with core
  -bearer string          Bearer token used to authenticate with core
  -id string              Edge package identifier
  -download-token string  Edge package download token
  -output string          Optional file path for writing the onboarding archive
  -format string          Download format: tar or json (default "tar")

Options for edge-package-token:
  -core-url string        Core API base URL (default http://localhost:8090)
  -id string              Edge package identifier
  -download-token string  Edge package download token

Options for edge-package-revoke:
  -core-url string        Core API base URL (default http://localhost:8090)
  -api-key string         API key used to authenticate with core
  -bearer string          Bearer token used to authenticate with core
  -id string              Edge package identifier
  -reason string          Optional revocation reason

Options for edge package create:
  --core-url string            Core API base URL (default http://localhost:8090)
  --api-key string             API key used to authenticate with core
  --bearer string              Bearer token used to authenticate with core
  --label string               Display label for the package (required)
  --component-type string      Component type (gateway, agent, checker[:kind], default gateway)
  --component-id string        Optional component identifier override
  --parent-type string         Parent component type (gateway, agent, checker)
  --parent-id string           Parent identifier
  --gateway-id string           Gateway identifier override
  --site string                Site/location note
  --metadata-json string       Metadata JSON payload
  --metadata-file string       Path to metadata JSON file (alternative to --metadata-json)
  --join-ttl duration          Join token TTL (e.g., 30m, 2h)
  --download-ttl duration      Download token TTL (e.g., 15m, 24h)
  --datasvc-endpoint string    Datasvc/KV gRPC endpoint override
  --checker-kind string        Checker kind (when component-type checker)
  --checker-config-json string Checker configuration JSON
  --output string              Output format: text or json (default text)

Options for edge package list:
  --core-url string        Core API base URL (default http://localhost:8090)
  --api-key string         API key used to authenticate with core
  --bearer string          Bearer token used to authenticate with core
  --limit int              Maximum number of packages to return (default 50)
  --status value           Filter by status (repeatable)
  --component-type value   Filter by component type (repeatable)
  --gateway-id string       Filter by gateway identifier
  --parent-id string       Filter by parent identifier
  --component-id string    Filter by component identifier
  --output string          Output format: text or json (default text)

Options for edge package show:
  --core-url string        Core API base URL (default http://localhost:8090)
  --api-key string         API key used to authenticate with core
  --bearer string          Bearer token used to authenticate with core
  --id string              Edge package identifier (required)
  --output string          Output format: text or json (default text)
  --reissue-token          Emit a signed edgepkg-v3 token using --download-token
  --download-token string  Download token to encode when --reissue-token is set

Options for auth login:
  --instance string      ServiceRadar instance base URL (default http://localhost:8090)
  --scope string         OAuth scope to request (default "dashboard.publish")
  --no-browser           Print the verification URL without opening a browser

Options for auth status:
  --instance string      Only show the credential for this instance

Options for auth logout:
  --instance string      Only remove the credential for this instance

Options for auth bcrypt-gen:
  --password string      Password to hash

Examples:
  # Authenticate via device-code flow and store the JWT
  srctl auth login --instance https://serviceradar.example.com

  # Show stored logins (tokens are never printed)
  srctl auth status

  # Remove a stored login
  srctl auth logout --instance https://serviceradar.example.com
`)
}
