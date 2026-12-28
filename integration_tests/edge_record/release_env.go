/*
 * Copyright 2026 Carver Automation Corporation.
 *
 * Licensed under the Apache License, Version 2.0 (the "License");
 * you may not use this file except in compliance with the License.
 * You may obtain a copy of the License at
 *
 *     http://www.apache.org/licenses/LICENSE-2.0
 *
 * Unless required by applicable law or agreed to in writing, software
 * distributed under the License is distributed on an "AS IS" BASIS,
 * WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
 * See the License for the specific language governing permissions and
 * limitations under the License.
 */

package verticalslice

import (
	cryptorand "crypto/rand"
	"encoding/base64"
	"fmt"
	"net/url"
	"os"
	"path/filepath"
)

func fixtureSSLMode(value string) string {
	if value == "" {
		return "disable"
	}
	return value
}

// GatewayEnvConfig documents and builds every environment variable this
// harness needs to boot elixir/serviceradar_agent_gateway's release for the
// vertical-slice test, confirmed by reading
// elixir/serviceradar_agent_gateway/config/runtime.exs and
// elixir/serviceradar_agent_gateway/lib/serviceradar_agent_gateway/application.ex's
// edge_server_ssl_opts!/0.
//
// CRITICAL: the gateway release includes elixir/serviceradar_core as a
// normal (not runtime: false) mix dependency, so `mix release` bundles and
// AUTO-STARTS :serviceradar_core alongside :serviceradar_agent_gateway in
// the SAME OS process -- core's own config/runtime.exs runs too, and it
// unconditionally raises at boot if DATABASE_URL is unset (line ~663) or
// CLOAK_KEY is unset (line ~501), regardless of EVENT_WRITER_ENABLED. Unlike
// serviceradar_core_elx's OWN runtime.exs (which builds a repo URL from
// piecewise CNPG_HOST/PORT/DATABASE/USERNAME/PASSWORD when DATABASE_URL is
// absent), serviceradar_core's own runtime.exs has NO such piecewise
// fallback -- it reads DATABASE_URL directly. So the gateway release needs
// DATABASE_URL and CLOAK_KEY set explicitly, or it crashes at boot before
// ever reaching its own gRPC listener.
type GatewayEnvConfig struct {
	GRPCPort     int
	ArtifactPort int
	MetricsPort  int
	// CertDir MUST contain files named exactly "gateway.pem", "gateway-key.pem"
	// and "root.pem" (application.ex:254-276, edge_server_ssl_opts!/0) -- the
	// gateway's gRPC TLS listener refuses to start ("No mTLS certs available
	// for agent gateway edge listeners") if any is missing. The caller is
	// responsible for staging a directory with those exact names (copy or
	// symlink from whatever certs.go produced).
	CertDir       string
	NATSURL       string
	NATSCredsFile string
	PartitionID   string
	GatewayID     string
	Domain        string
	// CNPGHost/Port/Database/Username/Password build the DATABASE_URL
	// serviceradar_core's own runtime.exs requires (see the type doc comment).
	// Use the SAME values passed to the paired CoreEnvConfig for this test run.
	CNPGHost     string
	CNPGPort     int
	CNPGDatabase string
	CNPGUsername string
	CNPGPassword string
	// CNPGSSLMode only selects verify_none-vs-disabled TLS on this release
	// (serviceradar_core's own runtime.exs has no CA-file/hostname-verification
	// support, unlike core_elx's wrapper) -- "disable" or any other value both
	// produce a working, if less strictly verified, connection.
	CNPGSSLMode string
	// CloakKey MUST be the SAME value passed to the paired CoreEnvConfig --
	// it does not need to match any real secret, but both releases connecting
	// to the SAME database with a mismatched key would be a needless
	// divergence from how these two processes are actually deployed together.
	CloakKey string
}

// Env returns the environment variables StartRelease should merge in to boot
// the gateway release for this test. AGENT_GATEWAY_NATS_TLS is deliberately
// "false": the embedded test NATS harness (natsjwt.go) authenticates via
// NKEY/JWT creds only, with no TLS listener. POOL_SIZE/CONTROL_REPO_POOL_SIZE
// are kept small (2) because this release's bundled serviceradar_core also
// opens its own Postgres connection pool purely to satisfy Application.start
// -- CNPG capacity for the required BazelCI check is a finite, preflighted
// budget (build/integration_shards.bzl), and this process does no
// database-heavy work of its own.
func (c GatewayEnvConfig) Env() map[string]string {
	sslMode := fixtureSSLMode(c.CNPGSSLMode)

	databaseURL := fmt.Sprintf(
		"ecto://%s:%s@%s:%d/%s",
		url.QueryEscape(c.CNPGUsername), url.QueryEscape(c.CNPGPassword), c.CNPGHost, c.CNPGPort, c.CNPGDatabase,
	)

	return map[string]string{
		"CLUSTER_ENABLED":               "false",
		"GATEWAY_GRPC_PORT":             fmt.Sprintf("%d", c.GRPCPort),
		"GATEWAY_ARTIFACT_PORT":         fmt.Sprintf("%d", c.ArtifactPort),
		"GATEWAY_METRICS_PORT":          fmt.Sprintf("%d", c.MetricsPort),
		"GATEWAY_CERT_DIR":              c.CertDir,
		"AGENT_GATEWAY_NATS_URL":        c.NATSURL,
		"NATS_URL":                      c.NATSURL,
		"AGENT_GATEWAY_NATS_TLS":        "false",
		"AGENT_GATEWAY_NATS_CREDS_FILE": c.NATSCredsFile,
		"GATEWAY_PARTITION_ID":          c.PartitionID,
		"GATEWAY_ID":                    c.GatewayID,
		"GATEWAY_DOMAIN":                c.Domain,
		"DATABASE_URL":                  databaseURL,
		"CNPG_SSL_MODE":                 sslMode,
		"CLOAK_KEY":                     c.CloakKey,
		"POOL_SIZE":                     "2",
		"CONTROL_REPO_POOL_SIZE":        "2",
	}
}

// Secrets returns every rendering of the shard password Env places in the
// gateway's environment: URL-escaped inside DATABASE_URL, and the raw form
// its bundled serviceradar_core holds once it has parsed that URL.
func (c GatewayEnvConfig) Secrets() []string {
	return cnpgPasswordForms(c.CNPGPassword)
}

// CoreEnvConfig connects Core to the same database and JetStream account as
// the Rust writer. Core publishes snapshots and owns block leases.
//
// CNPGHost/Port/Database/Username/Password below come from ShardCNPGConfig:
// this test's own sr_core_test_<run>_edge_record clone of the schema
// generation, created and described by //rust/integration-db binaries the
// harness executes (vertical_slice_test.go's provisionAndDescribeShard).
type CoreEnvConfig struct {
	ContractRegistryJSON string
	MetricsPort          int
	CNPGHost             string
	CNPGPort             int
	CNPGDatabase         string
	CNPGUsername         string
	CNPGPassword         string
	NATSURL              string
	NATSCredsFile        string
	// CloakKey is a base64-encoded 32-byte key; CLOAK_KEY (or CLOAK_KEY_FILE)
	// is a hard `raise` in runtime.exs:551 when config_env() == :prod (which
	// a real `mix release` always is) -- generate one fresh per test run with
	// GenerateCloakKey below, it never needs to decrypt anything real.
	CloakKey string
	// CNPGSSLMode is CNPG_SSL_MODE (elixir/serviceradar_core_elx/config/runtime.exs:651,
	// default "disable"). The shard database is password+TLS-verified (see
	// ShardCNPGConfig and vertical_slice_test.go's provisionAndDescribeShard), so the
	// harness sets this to the value describe_shard reported ("require"/"verify-ca"/"verify-full").
	CNPGSSLMode string
	// CNPGCAFile is CNPG_CA_FILE (runtime.exs:656-660) -- the CA the connection verifies
	// the server certificate against. Empty omits the env var (falls back to
	// runtime.exs's own CNPG_CERT_DIR-derived default, which is also empty here since no
	// CNPG_CERT_DIR is set).
	CNPGCAFile string
	// CNPGTLSServerName is CNPG_TLS_SERVER_NAME (runtime.exs:653), read only when
	// CNPGSSLMode is "verify-full". Empty omits the env var.
	CNPGTLSServerName string
}

// GenerateCloakKey returns a fresh base64-encoded 32-byte key suitable for
// CLOAK_KEY, matching the generation instructions in
// elixir/serviceradar_core_elx/config/runtime.exs:551-554.
func GenerateCloakKey() (string, error) {
	b := make([]byte, 32)
	if _, err := cryptorand.Read(b); err != nil {
		return "", fmt.Errorf("verticalslice: generate cloak key: %w", err)
	}
	return base64.StdEncoding.EncodeToString(b), nil
}

// coreRepoPoolSize is the core release's main Repo pool. It is larger than the
// gateway's because core does real database work here. Group D's rollback probe
// deliberately holds one connection for the whole hold, the state owner needs one
// to commit the next delivery, the harness's snapshot RPCs need one, and core's
// own boot-time jobs (advisory feeds, seeding, rollups) hold connections for
// tens of seconds. At 2, those jobs and the probe exhausted the pool: D2's
// snapshot was dropped from the queue and the restarted core in D3 could not
// commit the redelivered fixture in time. It must also fund
// ServiceRadar.Ingestion.WorkerBudget, which refuses to boot below eight: a
// three-connection reserve, four dedicated lane permits and one general permit.
const coreRepoPoolSize = "8"

// Env returns the environment variables StartRelease should merge in to boot
// Core with its telemetry services enabled for this test.
func (c CoreEnvConfig) Env() map[string]string {
	sslMode := fixtureSSLMode(c.CNPGSSLMode)

	env := map[string]string{
		"CLUSTER_ENABLED":                            "false",
		"SERVICERADAR_CORE_METRICS_PORT":             fmt.Sprintf("%d", c.MetricsPort),
		"SERVICERADAR_EDGE_RECORD_CONTRACT_REGISTRY": c.ContractRegistryJSON,
		"CNPG_HOST":            c.CNPGHost,
		"CNPG_PORT":            fmt.Sprintf("%d", c.CNPGPort),
		"CNPG_DATABASE":        c.CNPGDatabase,
		"CNPG_USERNAME":        c.CNPGUsername,
		"CNPG_PASSWORD":        c.CNPGPassword,
		"CNPG_SSL_MODE":        sslMode,
		"EVENT_WRITER_ENABLED": "false",
		// The snapshot publisher and lease manager use Core's shared connection.
		"NATS_ENABLED":                        "true",
		"TELEMETRY_WRITER_ENABLED":            "true",
		"NATS_URL":                            c.NATSURL,
		"NATS_TLS":                            "false",
		"NATS_CREDS_FILE":                     c.NATSCredsFile,
		"SERVICERADAR_NATS_REPLICAS":          "1",
		"SERVICERADAR_NATS_JETSTREAM_PROFILE": "compact",
		"CLOAK_KEY":                           c.CloakKey,
		"POOL_SIZE":                           coreRepoPoolSize,
		"CONTROL_REPO_POOL_SIZE":              "2",
		// The authority fixtures (authority_test.go) create disabled sweep
		// groups and issue their assignments by hand. Core's five-minute
		// LeasePassWorker cron correctly revokes assignments of disabled
		// groups, so a run that crossed a cron tick lost its fixture
		// authority mid-test (Group D's restarted core rejected the
		// redelivered record). Nothing on the edge-record path needs Oban;
		// Group H revokes through ProducerAssignments directly.
		"SERVICERADAR_CORE_OBAN_ENABLED": "false",
	}
	if c.CNPGCAFile != "" {
		env["CNPG_CA_FILE"] = c.CNPGCAFile
	}
	if c.CNPGTLSServerName != "" {
		env["CNPG_TLS_SERVER_NAME"] = c.CNPGTLSServerName
	}
	return env
}

// Secrets returns every rendering of the shard password Env places in the
// core release's environment: raw as CNPG_PASSWORD, and URL-escaped inside
// the DATABASE_URL runtime.exs assembles from it.
func (c CoreEnvConfig) Secrets() []string {
	return cnpgPasswordForms(c.CNPGPassword)
}

// cnpgPasswordForms returns password in every rendering the release
// environments carry it, URL-escaped first because that form can contain the
// raw one as a substring.
func cnpgPasswordForms(password string) []string {
	if password == "" {
		return nil
	}
	if escaped := url.QueryEscape(password); escaped != password {
		return []string{escaped, password}
	}
	return []string{password}
}

// ShardCNPGConfig is the JSON shape
// //rust/integration-db:describe_shard prints to stdout: this test's already-cloned
// sr_core_test_<run>_<shard> database's real connection identity, resolved from the typed SERVICERADAR_ENV=ci
// fixture (see that binary's moduledoc for why a Rust binary does this resolution
// instead of this package reimplementing it).
type ShardCNPGConfig struct {
	Host          string `json:"host"`
	Port          int    `json:"port"`
	Database      string `json:"database"`
	Username      string `json:"username"`
	Password      string `json:"password"`
	SSLMode       string `json:"sslmode"`
	TLSServerName string `json:"tls_server_name,omitempty"`
	CAPEMBase64   string `json:"ca_pem_base64,omitempty"`
	// AdminUsername/AdminPassword are the CREATEDB/DDL-capable role, distinct from
	// Username (which deliberately lacks it). Group D's forced-CNPG-rollback probe
	// uses these to transiently REVOKE/GRANT table privileges on the app role.
	AdminUsername string `json:"admin_username"`
	AdminPassword string `json:"admin_password"`
}

// WriteCAPEMFile decodes cfg.CAPEMBase64 (when present) and writes it to
// <dir>/cnpg-ca.pem, returning the path. Returns "" (no error) when there is no CA
// PEM to write.
func (cfg *ShardCNPGConfig) WriteCAPEMFile(dir string) (string, error) {
	if cfg == nil || cfg.CAPEMBase64 == "" {
		return "", nil
	}

	pem, err := base64.StdEncoding.DecodeString(cfg.CAPEMBase64)
	if err != nil {
		return "", fmt.Errorf("verticalslice: decode ca_pem_base64: %w", err)
	}

	if err := os.MkdirAll(dir, 0o755); err != nil {
		return "", fmt.Errorf("verticalslice: mkdir %s: %w", dir, err)
	}

	path := filepath.Join(dir, "cnpg-ca.pem")
	if err := os.WriteFile(path, pem, 0o644); err != nil { //nolint:gosec // a CA cert is public
		return "", fmt.Errorf("verticalslice: write %s: %w", path, err)
	}
	return path, nil
}
