/*
 * Copyright 2025 Carver Automation Corporation.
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

package cli

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"time"

	"github.com/carverauto/serviceradar/go/pkg/edgeonboarding"
	"github.com/carverauto/serviceradar/go/pkg/nats/accounts"
)

// Sentinel errors for per-agent / per-partition credential generation. These
// satisfy err113 by giving callers stable wrap targets to inspect with
// errors.Is rather than matching dynamic error strings.
var (
	ErrAgentIDRequired           = errors.New("agent id required for per-agent flow-collector creds")
	ErrAgentIDInvalidSubject     = errors.New("agent id contains characters disallowed in NATS subjects")
	ErrPartitionIDRequired       = errors.New("partition id required for per-partition core creds")
	ErrPartitionIDInvalidSubject = errors.New("partition id contains characters disallowed in NATS subjects")
)

const (
	defaultNATSOutputDir    = "/etc/nats"
	defaultNATSOperatorName = "serviceradar"
	defaultNATSBootstrapTTL = "24h"
	natsBootstrapEndpoint   = "/api/admin/nats/bootstrap"
	natsStatusEndpoint      = "/api/admin/nats/status"
	natsBootstrapTokenPath  = "/api/admin/nats/bootstrap-token"
	defaultPlatformAccount  = "platform"
	defaultPlatformUser     = "platform-services"
	defaultSystemUser       = "system-resolver"
)

// NatsBootstrapHandler handles flags for the nats-bootstrap subcommand.
type NatsBootstrapHandler struct{}

// Parse processes the command-line arguments for the nats-bootstrap subcommand.
func (NatsBootstrapHandler) Parse(args []string, cfg *CmdConfig) error {
	fs := flag.NewFlagSet("nats-bootstrap", flag.ExitOnError)
	coreURL := fs.String("core-url", defaultCoreURL, "ServiceRadar core base URL")
	apiKey := fs.String("api-key", "", "API key for authenticating with core")
	bearer := fs.String("bearer", "", "Bearer token for authenticating with core")
	token := fs.String("token", "", "Platform bootstrap token")
	outputDir := fs.String("output-dir", defaultNATSOutputDir, "Directory to write NATS configuration files")
	operatorName := fs.String("operator-name", defaultNATSOperatorName, "Name for the NATS operator")
	importSeed := fs.String("import-operator-seed", "", "Import existing operator seed instead of generating new")
	verify := fs.Bool("verify", false, "Verify existing NATS bootstrap configuration")
	configPath := fs.String("config", "", "Path to existing nats.conf for verification")
	local := fs.Bool("local", false, "Generate NATS operator and accounts locally without core API")
	noSystemAccount := fs.Bool("no-system-account", false, "Skip system account generation")
	jetstream := fs.Bool("jetstream", true, "Enable JetStream")
	jetstreamDir := fs.String("jetstream-dir", "/var/lib/nats/jetstream", "JetStream storage directory")
	tlsCert := fs.String("tls-cert", "", "Path to TLS certificate for NATS server")
	tlsKey := fs.String("tls-key", "", "Path to TLS private key for NATS server")
	tlsCA := fs.String("tls-ca", "", "Path to TLS CA certificate for client verification")
	noTLS := fs.Bool("no-tls", false, "Disable TLS for NATS server")
	writeSystemCreds := fs.Bool("write-system-creds", true, "Write system account creds when available")
	writePlatform := fs.Bool("write-platform-creds", true, "Generate platform account and creds when possible")
	platformAccount := fs.String("platform-account", defaultPlatformAccount, "Platform account name (empty to skip)")
	platformUser := fs.String("platform-user", defaultPlatformUser, "Platform account user name for creds")
	systemUser := fs.String("system-user", defaultSystemUser, "System account user name for creds")
	output := fs.String("output", "text", "Output format: text or json")

	if err := fs.Parse(args); err != nil {
		return fmt.Errorf("parsing nats-bootstrap flags: %w", err)
	}

	cfg.CoreAPIURL = *coreURL
	cfg.APIKey = *apiKey
	cfg.BearerToken = *bearer
	cfg.NATSBootstrapToken = *token
	cfg.NATSOutputDir = *outputDir
	cfg.NATSOperatorName = *operatorName
	cfg.NATSImportSeed = *importSeed
	cfg.NATSVerifyMode = *verify
	cfg.NATSConfigPath = *configPath
	cfg.NATSLocalBootstrap = *local
	cfg.NATSNoSystemAccount = *noSystemAccount
	cfg.NATSJetStream = *jetstream
	cfg.NATSJetStreamDir = *jetstreamDir
	cfg.NATSTLSCert = *tlsCert
	cfg.NATSTLSKey = *tlsKey
	cfg.NATSTLSCA = *tlsCA
	cfg.NATSNoTLS = *noTLS
	cfg.NATSWriteSystemCreds = *writeSystemCreds
	cfg.NATSWritePlatform = *writePlatform
	cfg.NATSPlatformAccount = strings.TrimSpace(*platformAccount)
	cfg.NATSPlatformUser = strings.TrimSpace(*platformUser)
	cfg.NATSSystemUser = strings.TrimSpace(*systemUser)
	cfg.NATSOutputFormat = strings.ToLower(strings.TrimSpace(*output))

	return nil
}

// AdminNatsBootstrapTokenHandler handles generating a new bootstrap token.
type AdminNatsBootstrapTokenHandler struct{}

// Parse processes the command-line arguments for the admin nats generate-bootstrap-token subcommand.
func (AdminNatsBootstrapTokenHandler) Parse(args []string, cfg *CmdConfig) error {
	fs := flag.NewFlagSet("admin nats generate-bootstrap-token", flag.ExitOnError)
	coreURL := fs.String("core-url", defaultCoreURL, "ServiceRadar core base URL")
	apiKey := fs.String("api-key", "", "API key for authenticating with core")
	bearer := fs.String("bearer", "", "Bearer token for authenticating with core")
	expires := fs.String("expires", defaultNATSBootstrapTTL, "Token expiration time (e.g., 24h, 4h)")
	output := fs.String("output", "text", "Output format: text or json")

	if err := fs.Parse(args); err != nil {
		return fmt.Errorf("parsing admin nats generate-bootstrap-token flags: %w", err)
	}

	cfg.CoreAPIURL = *coreURL
	cfg.APIKey = *apiKey
	cfg.BearerToken = *bearer
	cfg.NATSBootstrapExpires = *expires
	cfg.NATSOutputFormat = strings.ToLower(strings.TrimSpace(*output))

	return nil
}

// natsBootstrapAPIResponse represents the bootstrap response from the Core API.
type natsBootstrapAPIResponse struct {
	OperatorPublicKey      string `json:"operator_public_key"`
	OperatorSeed           string `json:"operator_seed,omitempty"`
	OperatorJWT            string `json:"operator_jwt"`
	SystemAccountPublicKey string `json:"system_account_public_key"`
	SystemAccountSeed      string `json:"system_account_seed,omitempty"`
	SystemAccountJWT       string `json:"system_account_jwt"`
}

// natsBootstrapTokenResponse represents the token generation response.
type natsBootstrapTokenResponse struct {
	Token     string    `json:"token"`
	ExpiresAt time.Time `json:"expires_at"`
}

// natsStatusResponse represents the NATS status response.
type natsStatusResponse struct {
	OperatorPublicKey string `json:"operator_public_key"`
	OperatorName      string `json:"operator_name"`
	IsInitialized     bool   `json:"is_initialized"`
}

// RunNatsBootstrap executes the NATS bootstrap process.
func RunNatsBootstrap(cfg *CmdConfig) error {
	if cfg.NATSVerifyMode {
		return runNatsBootstrapVerify(cfg)
	}

	if cfg.NATSLocalBootstrap {
		return runNatsBootstrapLocal(cfg)
	}

	return runNatsBootstrapCreate(cfg)
}

func runNatsBootstrapCreate(cfg *CmdConfig) error {
	if strings.TrimSpace(cfg.NATSBootstrapToken) == "" {
		return errNATSTokenRequired
	}

	coreURL := normaliseCoreURL(cfg.CoreAPIURL)

	// Build bootstrap request
	payload := map[string]interface{}{
		"token":                   strings.TrimSpace(cfg.NATSBootstrapToken),
		"operator_name":           cfg.NATSOperatorName,
		"generate_system_account": !cfg.NATSNoSystemAccount,
	}

	if seed := strings.TrimSpace(cfg.NATSImportSeed); seed != "" {
		payload["existing_operator_seed"] = seed
	}

	body, err := json.Marshal(payload)
	if err != nil {
		return fmt.Errorf("encode bootstrap request: %w", err)
	}

	// Call bootstrap API
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()

	endpoint := coreURL + natsBootstrapEndpoint
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, endpoint, bytes.NewReader(body))
	if err != nil {
		return fmt.Errorf("create bootstrap request: %w", err)
	}
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("Accept", "application/json")
	applyAuthHeaders(req, cfg)

	resp, err := newHTTPClient().Do(req)
	if err != nil {
		return fmt.Errorf("request NATS bootstrap: %w", err)
	}
	defer func() { _ = resp.Body.Close() }()

	if resp.StatusCode != http.StatusOK && resp.StatusCode != http.StatusCreated {
		message := readErrorBody(resp.Body)
		if message == "" {
			message = resp.Status
		}
		return fmt.Errorf("%w: %s", errCoreAPIError, message)
	}

	var result natsBootstrapAPIResponse
	if err := json.NewDecoder(resp.Body).Decode(&result); err != nil {
		return fmt.Errorf("decode bootstrap response: %w", err)
	}

	// Generate NATS configuration files
	return writeNATSBootstrapFiles(cfg, &result)
}

func runNatsBootstrapLocal(cfg *CmdConfig) error {
	operatorName := cfg.NATSOperatorName
	if operatorName == "" {
		operatorName = defaultNATSOperatorName
	}

	operator, result, err := accounts.BootstrapOperator(
		operatorName,
		strings.TrimSpace(cfg.NATSImportSeed),
		!cfg.NATSNoSystemAccount,
	)
	if err != nil {
		return fmt.Errorf("bootstrap operator locally: %w", err)
	}

	if operator == nil || result == nil {
		return errBootstrapMissingResult
	}

	response := &natsBootstrapAPIResponse{
		OperatorPublicKey:      result.OperatorPublicKey,
		OperatorSeed:           result.OperatorSeed,
		OperatorJWT:            result.OperatorJWT,
		SystemAccountPublicKey: result.SystemAccountPublicKey,
		SystemAccountSeed:      result.SystemAccountSeed,
		SystemAccountJWT:       result.SystemAccountJWT,
	}

	return writeNATSBootstrapFiles(cfg, response)
}

// natsBootstrapPaths holds all file paths generated during bootstrap.
type natsBootstrapPaths struct {
	outputDir                  string
	jwtDir                     string
	configPath                 string
	operatorJWTPath            string
	operatorSeedPath           string
	systemAccountPublicKeyPath string
	systemCredsPath            string
	platformCredsPath          string
	flowCollectorCredsPath     string
	platformAccountPublicKey   string
}

func writeNATSBootstrapFiles(cfg *CmdConfig, result *natsBootstrapAPIResponse) error {
	paths, err := writeNATSBootstrapCore(cfg, result)
	if err != nil {
		return err
	}

	return outputNATSBootstrapResult(cfg, result, paths)
}

func writeNATSBootstrapCore(cfg *CmdConfig, result *natsBootstrapAPIResponse) (*natsBootstrapPaths, error) {
	paths := &natsBootstrapPaths{
		outputDir: cfg.NATSOutputDir,
	}
	if paths.outputDir == "" {
		paths.outputDir = defaultNATSOutputDir
	}

	if err := createNATSDirectories(paths); err != nil {
		return nil, err
	}

	if err := writeOperatorFiles(paths, result); err != nil {
		return nil, err
	}

	if err := writeSystemAccountFiles(cfg, paths, result); err != nil {
		return nil, err
	}

	if err := writePlatformAccountFiles(cfg, paths, result); err != nil {
		return nil, err
	}

	if err := writeNATSServerConfig(cfg, paths, result); err != nil {
		return nil, err
	}

	return paths, nil
}

func createNATSDirectories(paths *natsBootstrapPaths) error {
	if err := os.MkdirAll(paths.outputDir, 0755); err != nil {
		return fmt.Errorf("create output directory %s: %w", paths.outputDir, err)
	}

	paths.jwtDir = filepath.Join(paths.outputDir, "jwt")
	if err := os.MkdirAll(paths.jwtDir, 0755); err != nil {
		return fmt.Errorf("create JWT directory %s: %w", paths.jwtDir, err)
	}

	return nil
}

func writeOperatorFiles(paths *natsBootstrapPaths, result *natsBootstrapAPIResponse) error {
	paths.operatorJWTPath = filepath.Join(paths.outputDir, "operator.jwt")
	if err := os.WriteFile(paths.operatorJWTPath, []byte(result.OperatorJWT), 0644); err != nil {
		return fmt.Errorf("write operator JWT: %w", err)
	}

	if result.OperatorSeed != "" {
		paths.operatorSeedPath = filepath.Join(paths.outputDir, "operator.seed")
		if err := os.WriteFile(paths.operatorSeedPath, []byte(result.OperatorSeed), 0600); err != nil {
			return fmt.Errorf("write operator seed: %w", err)
		}
	}

	return nil
}

func writeSystemAccountFiles(cfg *CmdConfig, paths *natsBootstrapPaths, result *natsBootstrapAPIResponse) error {
	if result.SystemAccountJWT != "" {
		systemAcctPath := filepath.Join(paths.jwtDir, result.SystemAccountPublicKey+".jwt")
		if err := os.WriteFile(systemAcctPath, []byte(result.SystemAccountJWT), 0644); err != nil {
			return fmt.Errorf("write system account JWT: %w", err)
		}

		systemJWTPath := filepath.Join(paths.outputDir, "system.jwt")
		if err := os.WriteFile(systemJWTPath, []byte(result.SystemAccountJWT), 0644); err != nil {
			return fmt.Errorf("write system.jwt: %w", err)
		}
	}

	if result.SystemAccountPublicKey != "" {
		paths.systemAccountPublicKeyPath = filepath.Join(paths.outputDir, "system_account.pub")
		if err := os.WriteFile(paths.systemAccountPublicKeyPath, []byte(result.SystemAccountPublicKey), 0644); err != nil {
			return fmt.Errorf("write system account public key: %w", err)
		}
	}

	if cfg.NATSWriteSystemCreds && result.SystemAccountSeed != "" {
		creds, err := generateSystemCreds(result.SystemAccountSeed, cfg.NATSSystemUser)
		if err != nil {
			return fmt.Errorf("generate system creds: %w", err)
		}

		paths.systemCredsPath = filepath.Join(paths.outputDir, "system.creds")
		if err := os.WriteFile(paths.systemCredsPath, []byte(creds), 0600); err != nil {
			return fmt.Errorf("write system.creds: %w", err)
		}
	}

	return nil
}

func writePlatformAccountFiles(cfg *CmdConfig, paths *natsBootstrapPaths, result *natsBootstrapAPIResponse) error {
	platformAccount := strings.TrimSpace(cfg.NATSPlatformAccount)
	if !cfg.NATSWritePlatform || platformAccount == "" {
		return nil
	}

	operatorName := strings.TrimSpace(cfg.NATSOperatorName)
	if operatorName == "" {
		operatorName = defaultNATSOperatorName
	}

	operatorSeed := strings.TrimSpace(result.OperatorSeed)
	if operatorSeed == "" {
		operatorSeed = strings.TrimSpace(cfg.NATSImportSeed)
	}

	if operatorSeed == "" {
		return errPlatformNoOperatorSeed
	}

	platformUser := cfg.NATSPlatformUser
	if platformUser == "" {
		platformUser = defaultPlatformUser
	}

	// The platform account owns every stream, so when a JetStream sizing
	// profile is loaded its quota follows the profile's max_file_store instead
	// of the fixed defaults. Without the variable the defaults stay.
	sizing, err := accounts.JetStreamSizingFromEnv(os.LookupEnv)
	if err != nil {
		return err
	}

	platformResult, platformCreds, err := generatePlatformAccount(
		operatorSeed,
		operatorName,
		platformAccount,
		result.SystemAccountPublicKey,
		platformUser,
		sizing,
	)
	if err != nil {
		return fmt.Errorf("generate platform account: %w", err)
	}

	paths.platformAccountPublicKey = platformResult.AccountPublicKey
	paths.platformCredsPath = filepath.Join(paths.outputDir, "platform.creds")
	if err := os.WriteFile(paths.platformCredsPath, []byte(platformCreds), 0600); err != nil {
		return fmt.Errorf("write platform.creds: %w", err)
	}

	flowCollectorCreds, err := generateFlowCollectorCreds(platformAccount, platformResult.AccountSeed)
	if err != nil {
		return fmt.Errorf("generate flow collector creds: %w", err)
	}
	paths.flowCollectorCredsPath = filepath.Join(paths.outputDir, "flow-collector.creds")
	if err := os.WriteFile(paths.flowCollectorCredsPath, []byte(flowCollectorCreds.CredsFileContent), 0600); err != nil {
		return fmt.Errorf("write flow-collector.creds: %w", err)
	}

	platformJWTPath := filepath.Join(paths.jwtDir, platformResult.AccountPublicKey+".jwt")
	if err := os.WriteFile(platformJWTPath, []byte(platformResult.AccountJWT), 0644); err != nil {
		return fmt.Errorf("write platform account JWT: %w", err)
	}

	return nil
}

func writeNATSServerConfig(cfg *CmdConfig, paths *natsBootstrapPaths, result *natsBootstrapAPIResponse) error {
	natsConfig := edgeonboarding.DefaultNATSServerConfig()
	natsConfig.OperatorJWTPath = paths.operatorJWTPath
	natsConfig.SystemAccountPublicKey = result.SystemAccountPublicKey
	natsConfig.ResolverDir = paths.jwtDir
	natsConfig.JetStreamEnabled = cfg.NATSJetStream
	natsConfig.JetStreamStoreDir = cfg.NATSJetStreamDir
	natsConfig.TLSEnabled = !cfg.NATSNoTLS

	if cfg.NATSTLSCert != "" {
		natsConfig.TLSCertPath = cfg.NATSTLSCert
	}
	if cfg.NATSTLSKey != "" {
		natsConfig.TLSKeyPath = cfg.NATSTLSKey
	}
	if cfg.NATSTLSCA != "" {
		natsConfig.TLSCAPath = cfg.NATSTLSCA
	}

	configContent, err := edgeonboarding.GenerateNATSConfig(natsConfig)
	if err != nil {
		return fmt.Errorf("generate NATS config: %w", err)
	}

	paths.configPath = filepath.Join(paths.outputDir, "nats.conf")
	if err := os.WriteFile(paths.configPath, configContent, 0644); err != nil {
		return fmt.Errorf("write nats.conf: %w", err)
	}

	return nil
}

func outputNATSBootstrapResult(cfg *CmdConfig, result *natsBootstrapAPIResponse, paths *natsBootstrapPaths) error {
	if cfg.NATSOutputFormat == outputFormatJSON {
		return outputNATSBootstrapJSON(result, paths)
	}
	outputNATSBootstrapText(result, paths)
	return nil
}

func outputNATSBootstrapJSON(result *natsBootstrapAPIResponse, paths *natsBootstrapPaths) error {
	output := map[string]interface{}{
		"operator_public_key":            result.OperatorPublicKey,
		"system_account_public_key":      result.SystemAccountPublicKey,
		"config_path":                    paths.configPath,
		"operator_jwt_path":              paths.operatorJWTPath,
		"operator_seed_path":             paths.operatorSeedPath,
		"jwt_resolver_dir":               paths.jwtDir,
		"system_account_public_key_path": paths.systemAccountPublicKeyPath,
		"system_creds_path":              paths.systemCredsPath,
		"platform_creds_path":            paths.platformCredsPath,
		"flow_collector_creds_path":      paths.flowCollectorCredsPath,
		"platform_account_public_key":    paths.platformAccountPublicKey,
	}
	if result.OperatorSeed != "" {
		output["operator_seed"] = result.OperatorSeed
	}
	if result.SystemAccountSeed != "" {
		output["system_account_seed"] = result.SystemAccountSeed
	}
	data, err := json.MarshalIndent(output, "", "  ")
	if err != nil {
		return fmt.Errorf("encode output: %w", err)
	}
	fmt.Println(string(data))
	return nil
}

func outputNATSBootstrapText(result *natsBootstrapAPIResponse, paths *natsBootstrapPaths) {
	fmt.Printf("NATS Server Bootstrap Complete\n")
	fmt.Printf("==============================\n")
	fmt.Printf("Operator Public Key    : %s\n", result.OperatorPublicKey)
	fmt.Printf("System Account Key     : %s\n", result.SystemAccountPublicKey)
	fmt.Printf("Configuration File     : %s\n", paths.configPath)
	fmt.Printf("Operator JWT           : %s\n", paths.operatorJWTPath)
	if paths.operatorSeedPath != "" {
		fmt.Printf("Operator Seed File     : %s\n", paths.operatorSeedPath)
	}
	fmt.Printf("JWT Resolver Directory : %s\n", paths.jwtDir)
	if paths.systemAccountPublicKeyPath != "" {
		fmt.Printf("System Account Key File: %s\n", paths.systemAccountPublicKeyPath)
	}
	if paths.systemCredsPath != "" {
		fmt.Printf("System Creds           : %s\n", paths.systemCredsPath)
	}
	if paths.platformCredsPath != "" {
		fmt.Printf("Platform Creds         : %s\n", paths.platformCredsPath)
	}
	if paths.platformAccountPublicKey != "" {
		fmt.Printf("Platform Account Key   : %s\n", paths.platformAccountPublicKey)
	}
	fmt.Println()

	if result.OperatorSeed != "" {
		fmt.Printf("IMPORTANT: Store the operator seed securely!\n")
		fmt.Printf("Operator Seed: %s\n", result.OperatorSeed)
	}
	if result.SystemAccountSeed != "" {
		fmt.Printf("System Account Seed: %s\n", result.SystemAccountSeed)
	}

	fmt.Println()
	fmt.Println("To start NATS server:")
	fmt.Printf("  nats-server -c %s\n", paths.configPath)
}

func generateSystemCreds(systemAccountSeed string, userName string) (string, error) {
	if strings.TrimSpace(systemAccountSeed) == "" {
		return "", errSystemAccountSeedReq
	}

	if userName == "" {
		userName = defaultSystemUser
	}

	permissions := &accounts.UserPermissions{
		PublishAllow:   []string{"$SYS.REQ.ACCOUNT.*.CLAIMS.UPDATE"},
		SubscribeAllow: []string{"_INBOX.>"},
		AllowResponses: true,
		MaxResponses:   10,
	}

	creds, err := accounts.GenerateUserCredentials(
		"SYS",
		systemAccountSeed,
		userName,
		accounts.CredentialTypeService,
		permissions,
		0,
	)
	if err != nil {
		return "", err
	}

	return creds.CredsFileContent, nil
}

func generatePlatformAccount(
	operatorSeed string,
	operatorName string,
	accountName string,
	systemAccountPublicKey string,
	userName string,
	sizing *accounts.JetStreamSizing,
) (*accounts.AccountResult, string, error) {
	if strings.TrimSpace(operatorName) == "" {
		operatorName = defaultNATSOperatorName
	}

	cfg := &accounts.OperatorConfig{
		Name:                   operatorName,
		OperatorSeed:           operatorSeed,
		SystemAccountPublicKey: systemAccountPublicKey,
	}

	operator, err := accounts.NewOperator(cfg)
	if err != nil {
		return nil, "", err
	}

	// The single-tenant platform account must NOT apply multi-tenant
	// namespace subject mappings (e.g. logs.> -> platform.logs.>):
	// JetStream streams and EventWriter bind to canonical unprefixed
	// subjects, and NATS evaluates user ACLs against the mapped subject.
	signer := accounts.NewAccountSigner(operator).
		WithJetStreamSizing(sizing).
		WithoutDefaultSubjectMappings()

	account, err := signer.CreateAccount(accountName, nil, nil, nil)
	if err != nil {
		return nil, "", err
	}

	// Subject-scoping model (B-5): the platform-services credential is the
	// shared core/admin identity used by ServiceRadar control-plane
	// components, gateway, datasvc, and non-flow collectors in Compose and
	// local NATS bootstrap installs. It needs broad read access on flow.>
	// and flows.raw.> and publish/subscribe access on canonical platform
	// telemetry, event, KV, and object-store subjects. This credential must
	// NOT publish raw host-slice telemetry (flow.host-slice.>), must NOT
	// publish pre-normalized log batches (logs.normalized.>), and must NOT
	// touch $SYS.> (system-account exclusive).
	//
	// Per-agent credentials (per-host flow-collector JWTs) should be issued
	// with GenerateAgentFlowCollectorCreds, which scopes publish to a
	// single flow.host-slice.<agent_id> subject.
	permissions := &accounts.UserPermissions{
		PublishAllow: []string{
			"flow.attributed.>",
			"flow.raw.>",
			"flows.raw.>",
			"flows.*.processed",
			"flows.attribution.observations",
			"logs.>",
			"live.logs.>",
			"events.>",
			"config.>",
			"otel.>",
			"metrics.>",
			"telemetry.>",
			"availability.transitions.>",
			"mtr.results.>",
			"scans.results.>",
			"signals.analytics.>",
			"notifications.>",
			"rum.beacons.>",
			"pdns.ocsf",
			"pdns.ocsf.>",
			"bmp.events.>",
			"arancini.>",
			"siem.events.>",
			"falco.>",
			"trivy.report.>",
			"inventory.k8s.>",
			"addons.records.>",
			"camera.recording.blocks.v1",
			"vulnerability.assessment.transitions.>",
			"exposure.>",
			"serviceradar.horizon.>",
			"vantage.rpc.>",
			"integrity.>",
			"$KV.>",
			"$JS.API.>",
			"$JS.ACK.>",
			// Object-store writes for platform buckets (plugins, datasvc
			// objects, FieldSurvey artifacts, threat-intel raw payloads).
			// Object PUTs publish chunks to $O.<bucket>.C.<nuid> and metadata
			// to $O.<bucket>.M.<key>; large-object PUTs also require replying
			// to JetStream flow-control on $JS.FC.OBJ_<bucket>.>.
			"$O.serviceradar_plugins.>",
			"$JS.FC.OBJ_serviceradar_plugins.>",
			"$O.serviceradar-objects.>",
			"$JS.FC.OBJ_serviceradar-objects.>",
			"$O.serviceradar_fieldsurvey.>",
			"$JS.FC.OBJ_serviceradar_fieldsurvey.>",
			"$O.serviceradar_threat_intel.>",
			"$JS.FC.OBJ_serviceradar_threat_intel.>",
			"_INBOX.>",
		},
		PublishDeny: []string{"$SYS.>", "logs.normalized.>"},
		SubscribeAllow: []string{
			"flow.host-slice.>",
			"flow.attributed.>",
			"flow.raw.>",
			"flows.raw.>",
			"flows.*.processed",
			"flows.attribution.observations",
			"logs.>",
			"live.logs.>",
			"events.>",
			"config.>",
			"otel.>",
			"metrics.>",
			"telemetry.>",
			"availability.transitions.>",
			"mtr.results.>",
			"scans.results.>",
			"signals.analytics.>",
			"notifications.>",
			"rum.beacons.>",
			"pdns.ocsf",
			"pdns.ocsf.>",
			"bmp.events.>",
			"arancini.>",
			"siem.events.>",
			"falco.>",
			"trivy.report.>",
			"inventory.k8s.>",
			"addons.records.>",
			"camera.recording.blocks.v1",
			"vulnerability.assessment.transitions.>",
			"exposure.>",
			"serviceradar.horizon.>",
			"vantage.rpc.>",
			"integrity.>",
			"$KV.>",
			"$JS.API.>",
			"$JS.ACK.>",
			// Object-store reads (GET) for platform buckets.
			"$O.serviceradar_plugins.>",
			"$O.serviceradar-objects.>",
			"$O.serviceradar_fieldsurvey.>",
			"$O.serviceradar_threat_intel.>",
			"_INBOX.>",
		},
		SubscribeDeny:  []string{"$SYS.>"},
		AllowResponses: true,
		MaxResponses:   1000,
	}

	if userName == "" {
		userName = defaultPlatformUser
	}

	creds, err := accounts.GenerateUserCredentials(
		accountName,
		account.AccountSeed,
		userName,
		accounts.CredentialTypeService,
		permissions,
		0,
	)
	if err != nil {
		return nil, "", err
	}

	return account, creds.CredsFileContent, nil
}

// GenerateAgentFlowCollectorCreds issues a NATS user JWT scoped to a single
// agent's host-slice subject. This is the B-5 building block for true
// per-agent NATS subject ACLs: each flow-collector instance receives a
// credential that can only publish to flow.host-slice.<agentID> (and the
// JetStream control / inbox subjects required to operate). Subscribing to
// any flow.* subject is denied, so a compromised agent cannot read peer
// telemetry.
//
// Callers should provision per-agent creds at agent enrollment and rotate
// them on the standard JWT expiration cadence. The accountSeed is the
// platform account's seed, typically held by core and never written to
// agent disk in cleartext.
func GenerateAgentFlowCollectorCreds(
	accountName string,
	accountSeed string,
	agentID string,
	expirationSeconds int64,
) (*accounts.UserCredentials, error) {
	if strings.TrimSpace(agentID) == "" {
		return nil, ErrAgentIDRequired
	}
	if !isSafeSubjectToken(agentID) {
		return nil, fmt.Errorf("%w: %q", ErrAgentIDInvalidSubject, agentID)
	}

	subject := "flow.host-slice." + agentID

	permissions := &accounts.UserPermissions{
		PublishAllow: append([]string{subject}, flowCollectorStreamPermissions()...),
		PublishDeny:  []string{"$SYS.>", "flow.attributed.>"},
		SubscribeAllow: []string{
			"_INBOX.>",
			"config.flow-collector." + agentID + ".>",
		},
		SubscribeDeny:  []string{"$SYS.>", "flow.host-slice.>", "flow.attributed.>"},
		AllowResponses: true,
		MaxResponses:   16,
	}

	userName := "flow-collector-" + agentID

	return accounts.GenerateUserCredentials(
		accountName,
		accountSeed,
		userName,
		accounts.CredentialTypeService,
		permissions,
		expirationSeconds,
	)
}

func generateFlowCollectorCreds(accountName string, accountSeed string) (*accounts.UserCredentials, error) {
	permissions := &accounts.UserPermissions{
		PublishAllow: append([]string{
			"flow.host-slice.>",
			"flow.raw.>",
			"flows.raw.>",
		}, flowCollectorStreamPermissions()...),
		PublishDeny:    []string{"$SYS.>", "flow.attributed.>"},
		SubscribeAllow: []string{"_INBOX.>", "config.flow-collector.>"},
		SubscribeDeny:  []string{"$SYS.>", "flow.host-slice.>", "flow.attributed.>"},
		AllowResponses: true,
		MaxResponses:   16,
	}

	return accounts.GenerateUserCredentials(
		accountName,
		accountSeed,
		"flow-collector",
		accounts.CredentialTypeService,
		permissions,
		0,
	)
}

func flowCollectorStreamPermissions() []string {
	return []string{
		"$JS.API.STREAM.INFO.flows",
		"$JS.API.STREAM.CREATE.flows",
		"$JS.API.STREAM.UPDATE.flows",
		"$JS.API.STREAM.INFO.events",
		"$JS.API.STREAM.UPDATE.events",
	}
}

// GeneratePartitionCoreCreds issues a NATS user JWT scoped to a single
// partition's core / control-plane identity.
//
// ServiceRadar runs one deployment per partition (see
// elixir/serviceradar_core/CLAUDE.md "Instance Isolation Model"); each
// core-elx process knows its own partition_id at boot from
// SERVICERADAR_OTX_PARTITION. Issuing a partition-scoped credential at
// deployment bootstrap binds NATS authority for that deployment's
// control-plane subjects.
//
// The permission shape:
//
//   - PublishAllow lists the control subjects core legitimately publishes
//     (flow.raw.>, flows.raw.>, logs.>, live.logs.>, events.>, config.>,
//     JetStream control, inboxes). Attributed-flow DB writes are
//     in-process/in-cluster and no longer publish/read back through
//     flow.attributed.*.
//   - PublishDeny holds $SYS.> (reserved for the system account on
//     every identity) and logs.normalized.>, whose batches only the log
//     collector may publish.
//   - SubscribeAllow lists the raw flow, log, event, config, JetStream,
//     and inbox subjects core consumes.
//   - SubscribeDeny denies $SYS.> for symmetry with other identities.
//
// Callers should provision per-partition core creds at deployment
// bootstrap and rotate them on the standard JWT expiration cadence.
// accountSeed is the platform account's seed, typically held by the
// bootstrap operator and never written to long-lived agent disk.
func GeneratePartitionCoreCreds(
	accountName string,
	accountSeed string,
	partitionID string,
	expirationSeconds int64,
) (*accounts.UserCredentials, error) {
	if strings.TrimSpace(partitionID) == "" {
		return nil, ErrPartitionIDRequired
	}
	if !isSafeSubjectToken(partitionID) {
		return nil, fmt.Errorf("%w: %q", ErrPartitionIDInvalidSubject, partitionID)
	}

	permissions := &accounts.UserPermissions{
		PublishAllow: []string{
			"flow.raw.>",
			"flows.raw.>",
			"logs.>",
			"live.logs.>",
			"events.>",
			"config.>",
			"$JS.API.>",
			"$JS.ACK.>",
			"_INBOX.>",
		},
		PublishDeny: []string{"$SYS.>", "logs.normalized.>"},
		SubscribeAllow: []string{
			"flow.raw.>",
			"flows.raw.>",
			"logs.>",
			"events.>",
			"config.>",
			"$JS.API.>",
			"$JS.ACK.>",
			"_INBOX.>",
		},
		SubscribeDeny:  []string{"$SYS.>"},
		AllowResponses: true,
		MaxResponses:   1000,
	}

	userName := "core-" + partitionID

	return accounts.GenerateUserCredentials(
		accountName,
		accountSeed,
		userName,
		accounts.CredentialTypeService,
		permissions,
		expirationSeconds,
	)
}

// isSafeSubjectToken mirrors the validation applied to host_slice agent_id
// values in rust/flow-collector/src/host_slice.rs so per-agent JWTs can
// only be issued for tokens that are safe to embed in a NATS subject.
func isSafeSubjectToken(token string) bool {
	if token == "" {
		return false
	}
	for _, r := range token {
		switch {
		case r >= 'a' && r <= 'z',
			r >= 'A' && r <= 'Z',
			r >= '0' && r <= '9',
			r == '-',
			r == '_':
			continue
		default:
			return false
		}
	}
	return true
}

func runNatsBootstrapVerify(cfg *CmdConfig) error {
	configPath := cfg.NATSConfigPath
	if configPath == "" {
		configPath = filepath.Join(cfg.NATSOutputDir, "nats.conf")
	}

	// Check if config file exists
	if _, err := os.Stat(configPath); os.IsNotExist(err) {
		return fmt.Errorf("%w: %s", errNATSConfigNotFound, configPath)
	}

	// Read config file
	content, err := os.ReadFile(configPath)
	if err != nil {
		return fmt.Errorf("read config file: %w", err)
	}

	// Basic validation - check for required fields
	configStr := string(content)
	checks := []struct {
		name    string
		pattern string
	}{
		{"operator", "operator:"},
		{"system_account", "system_account:"},
		{"resolver", "resolver:"},
	}

	fmt.Printf("Verifying NATS configuration: %s\n", configPath)
	fmt.Println()

	allPassed := true
	for _, check := range checks {
		if strings.Contains(configStr, check.pattern) {
			fmt.Printf("[OK] %s configuration found\n", check.name)
		} else {
			fmt.Printf("[FAIL] %s configuration missing\n", check.name)
			allPassed = false
		}
	}

	// Check operator JWT file
	outputDir := filepath.Dir(configPath)
	operatorJWTPath := filepath.Join(outputDir, "operator.jwt")
	if _, err := os.Stat(operatorJWTPath); err == nil {
		fmt.Printf("[OK] Operator JWT found at %s\n", operatorJWTPath)
	} else {
		fmt.Printf("[FAIL] Operator JWT not found at %s\n", operatorJWTPath)
		allPassed = false
	}

	// Check JWT resolver directory
	jwtDir := filepath.Join(outputDir, "jwt")
	if info, err := os.Stat(jwtDir); err == nil && info.IsDir() {
		fmt.Printf("[OK] JWT resolver directory found at %s\n", jwtDir)
	} else {
		fmt.Printf("[FAIL] JWT resolver directory not found at %s\n", jwtDir)
		allPassed = false
	}

	fmt.Println()
	if allPassed {
		fmt.Println("NATS bootstrap configuration verified successfully.")
		return nil
	}

	return errNATSVerifyFailed
}

// RunAdminNatsGenerateBootstrapToken generates a new platform bootstrap token.
func RunAdminNatsGenerateBootstrapToken(cfg *CmdConfig) error {
	coreURL := normaliseCoreURL(cfg.CoreAPIURL)

	// Parse expiration duration
	expiresDuration, err := time.ParseDuration(cfg.NATSBootstrapExpires)
	if err != nil {
		return fmt.Errorf("invalid expiration duration: %w", err)
	}

	payload := map[string]interface{}{
		"expires_in_seconds": int(expiresDuration.Seconds()),
	}

	body, err := json.Marshal(payload)
	if err != nil {
		return fmt.Errorf("encode token request: %w", err)
	}

	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()

	endpoint := coreURL + natsBootstrapTokenPath
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, endpoint, bytes.NewReader(body))
	if err != nil {
		return fmt.Errorf("create token request: %w", err)
	}
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("Accept", "application/json")
	applyAuthHeaders(req, cfg)

	resp, err := newHTTPClient().Do(req)
	if err != nil {
		return fmt.Errorf("request bootstrap token: %w", err)
	}
	defer func() { _ = resp.Body.Close() }()

	if resp.StatusCode != http.StatusOK && resp.StatusCode != http.StatusCreated {
		message := readErrorBody(resp.Body)
		if message == "" {
			message = resp.Status
		}
		return fmt.Errorf("%w: %s", errCoreAPIError, message)
	}

	var result natsBootstrapTokenResponse
	if err := json.NewDecoder(resp.Body).Decode(&result); err != nil {
		return fmt.Errorf("decode token response: %w", err)
	}

	if cfg.NATSOutputFormat == outputFormatJSON {
		data, err := json.MarshalIndent(result, "", "  ")
		if err != nil {
			return fmt.Errorf("encode output: %w", err)
		}
		fmt.Println(string(data))
	} else {
		fmt.Printf("Bootstrap Token: %s\n", result.Token)
		fmt.Printf("Expires At     : %s\n", result.ExpiresAt.Format(time.RFC3339))
		fmt.Println()
		fmt.Println("Use this token with: srctl nats-bootstrap --token <token>")
	}

	return nil
}

// RunAdminNatsStatus retrieves the current NATS operator status.
func RunAdminNatsStatus(cfg *CmdConfig) error {
	coreURL := normaliseCoreURL(cfg.CoreAPIURL)

	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()

	endpoint := coreURL + natsStatusEndpoint
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, endpoint, nil)
	if err != nil {
		return fmt.Errorf("create status request: %w", err)
	}
	req.Header.Set("Accept", "application/json")
	applyAuthHeaders(req, cfg)

	resp, err := newHTTPClient().Do(req)
	if err != nil {
		return fmt.Errorf("request NATS status: %w", err)
	}
	defer func() { _ = resp.Body.Close() }()

	if resp.StatusCode != http.StatusOK {
		message := readErrorBody(resp.Body)
		if message == "" {
			message = resp.Status
		}
		return fmt.Errorf("%w: %s", errCoreAPIError, message)
	}

	var result natsStatusResponse
	if err := json.NewDecoder(resp.Body).Decode(&result); err != nil {
		return fmt.Errorf("decode status response: %w", err)
	}

	if cfg.NATSOutputFormat == outputFormatJSON {
		data, err := json.MarshalIndent(result, "", "  ")
		if err != nil {
			return fmt.Errorf("encode output: %w", err)
		}
		fmt.Println(string(data))
	} else {
		fmt.Printf("NATS Operator Status\n")
		fmt.Printf("====================\n")
		fmt.Printf("Initialized    : %t\n", result.IsInitialized)
		if result.IsInitialized {
			fmt.Printf("Operator Name  : %s\n", result.OperatorName)
			fmt.Printf("Operator Key   : %s\n", result.OperatorPublicKey)
		}
	}

	return nil
}

// AdminNatsHandler handles multi-level `admin nats ...` commands.
type AdminNatsHandler struct{}

// Parse dispatches nested admin nats commands.
func (AdminNatsHandler) Parse(args []string, cfg *CmdConfig) error {
	if len(args) == 0 {
		return errAdminNatsCommandRequired
	}

	action := strings.ToLower(strings.TrimSpace(args[0]))
	cfg.AdminNatsAction = action

	subArgs := args[1:]
	switch action {
	case "generate-bootstrap-token":
		return (AdminNatsBootstrapTokenHandler{}).Parse(subArgs, cfg)
	case "status":
		return parseAdminNatsStatusFlags(subArgs, cfg)
	case "accounts":
		return parseAdminNatsAccountFlags(subArgs, cfg)
	default:
		return fmt.Errorf("%w: %s", errAdminNatsUnknownAction, action)
	}
}

func parseAdminNatsStatusFlags(args []string, cfg *CmdConfig) error {
	fs := flag.NewFlagSet("admin nats status", flag.ExitOnError)
	coreURL := fs.String("core-url", defaultCoreURL, "ServiceRadar core base URL")
	apiKey := fs.String("api-key", "", "API key for authenticating with core")
	bearer := fs.String("bearer", "", "Bearer token for authenticating with core")
	output := fs.String("output", "text", "Output format: text or json")

	if err := fs.Parse(args); err != nil {
		return fmt.Errorf("parsing admin nats status flags: %w", err)
	}

	cfg.CoreAPIURL = *coreURL
	cfg.APIKey = *apiKey
	cfg.BearerToken = *bearer
	cfg.NATSOutputFormat = strings.ToLower(strings.TrimSpace(*output))

	return nil
}

func parseAdminNatsAccountFlags(args []string, cfg *CmdConfig) error {
	fs := flag.NewFlagSet("admin nats accounts", flag.ExitOnError)
	coreURL := fs.String("core-url", defaultCoreURL, "ServiceRadar core base URL")
	apiKey := fs.String("api-key", "", "API key for authenticating with core")
	bearer := fs.String("bearer", "", "Bearer token for authenticating with core")
	output := fs.String("output", "text", "Output format: text or json")
	limit := fs.Int("limit", 50, "Maximum number of accounts to return")

	if err := fs.Parse(args); err != nil {
		return fmt.Errorf("parsing admin nats accounts flags: %w", err)
	}

	cfg.CoreAPIURL = *coreURL
	cfg.APIKey = *apiKey
	cfg.BearerToken = *bearer
	cfg.NATSOutputFormat = strings.ToLower(strings.TrimSpace(*output))
	cfg.NATSAccountLimit = *limit

	return nil
}

// RunAdminNatsCommand dispatches admin nats subcommands.
func RunAdminNatsCommand(cfg *CmdConfig) error {
	switch cfg.AdminNatsAction {
	case "generate-bootstrap-token":
		return RunAdminNatsGenerateBootstrapToken(cfg)
	case "status":
		return RunAdminNatsStatus(cfg)
	case "accounts":
		return RunAdminNatsAccounts(cfg)
	default:
		return fmt.Errorf("%w: %s", errAdminNatsUnknownAction, cfg.AdminNatsAction)
	}
}

// RunAdminNatsAccounts lists all NATS accounts.
func RunAdminNatsAccounts(cfg *CmdConfig) error {
	coreURL := normaliseCoreURL(cfg.CoreAPIURL)

	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()

	endpoint := fmt.Sprintf("%s/api/admin/nats/accounts?limit=%d", coreURL, cfg.NATSAccountLimit)
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, endpoint, nil)
	if err != nil {
		return fmt.Errorf("create accounts request: %w", err)
	}
	req.Header.Set("Accept", "application/json")
	applyAuthHeaders(req, cfg)

	resp, err := newHTTPClient().Do(req)
	if err != nil {
		return fmt.Errorf("request NATS accounts: %w", err)
	}
	defer func() { _ = resp.Body.Close() }()

	if resp.StatusCode != http.StatusOK {
		message := readErrorBody(resp.Body)
		if message == "" {
			message = resp.Status
		}
		return fmt.Errorf("%w: %s", errCoreAPIError, message)
	}

	// Read response body
	body, err := io.ReadAll(resp.Body)
	if err != nil {
		return fmt.Errorf("read response: %w", err)
	}

	if cfg.NATSOutputFormat == outputFormatJSON {
		fmt.Println(string(body))
	} else {
		// Parse and display in table format
		var accounts []map[string]interface{}
		if err := json.Unmarshal(body, &accounts); err != nil {
			return fmt.Errorf("decode accounts response: %w", err)
		}

		if len(accounts) == 0 {
			fmt.Println("No NATS accounts found.")
			return nil
		}

		fmt.Printf("%-36s  %-20s  %-15s  %s\n", "ACCOUNT ID", "NAME", "STATUS", "ACCOUNT KEY")
		fmt.Println(strings.Repeat("-", 100))
		for _, a := range accounts {
			accountID, _ := a["id"].(string)
			name, _ := a["name"].(string)
			status, _ := a["nats_account_status"].(string)
			accountKey, _ := a["nats_account_public_key"].(string)
			fmt.Printf("%-36s  %-20s  %-15s  %s\n", accountID, name, status, accountKey)
		}
	}

	return nil
}
