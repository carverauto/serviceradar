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
	"net/http"
	"strings"
	"time"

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
