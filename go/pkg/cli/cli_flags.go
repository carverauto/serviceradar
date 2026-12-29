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
	"encoding/json"
	"flag"
	"fmt"
	"os"
	"strings"
	"time"
)

// UpdateConfigHandler handles flags for the update-config subcommand.
type UpdateConfigHandler struct{}

// Parse processes the command-line arguments for the update-config subcommand.
func (UpdateConfigHandler) Parse(args []string, cfg *CmdConfig) error {
	fs := flag.NewFlagSet("update-config", flag.ExitOnError)
	configFile := fs.String("file", "", "path to core.json config file")
	adminHash := fs.String("admin-hash", "", "bcrypt hash for admin user")
	dbPasswordFile := fs.String("db-password-file", "", "path to file containing database password (e.g., generated_password.txt)")

	if err := fs.Parse(args); err != nil {
		return fmt.Errorf("parsing update-config flags: %w", err)
	}

	cfg.ConfigFile = *configFile
	cfg.AdminHash = *adminHash
	cfg.DBPasswordFile = *dbPasswordFile

	return nil
}

// UpdateGatewayHandler handles flags for the update-gateway subcommand
type UpdateGatewayHandler struct{}

// Parse processes the command-line arguments for the update-gateway subcommand.
func (UpdateGatewayHandler) Parse(args []string, cfg *CmdConfig) error {
	fs := flag.NewFlagSet("update-gateway", flag.ExitOnError)
	gatewayFile := fs.String("file", "", "path to gateway.json config file")
	action := fs.String("action", "add", "action to perform: add or remove")
	agent := fs.String("agent", "local-agent", "agent name in gateway.json")
	serviceType := fs.String("type", "", "service type (e.g., sysmon, snmp)")
	serviceName := fs.String("name", "", "service name")
	serviceDetails := fs.String("details", "", "service details (e.g., IP:port for grpc)")
	enableAll := fs.Bool("enable-all", false, "enable all standard checkers")

	if err := fs.Parse(args); err != nil {
		return fmt.Errorf("parsing update-gateway flags: %w", err)
	}

	cfg.GatewayFile = *gatewayFile
	cfg.Action = *action
	cfg.Agent = *agent
	cfg.ServiceType = *serviceType
	cfg.ServiceName = *serviceName
	cfg.ServiceDetails = *serviceDetails
	cfg.EnableAllOnInit = *enableAll

	return nil
}

// EdgePackageDownloadHandler handles flags for downloading onboarding artifacts.
type EdgePackageDownloadHandler struct{}

// Parse reads flags for the edge-package-download subcommand.
func (EdgePackageDownloadHandler) Parse(args []string, cfg *CmdConfig) error {
	fs := flag.NewFlagSet("edge-package-download", flag.ExitOnError)
	coreURL := fs.String("core-url", defaultCoreURL, "ServiceRadar core base URL")
	apiKey := fs.String("api-key", "", "API key for authenticating with core")
	bearer := fs.String("bearer", "", "Bearer token for authenticating with core")
	packageID := fs.String("id", "", "Edge package identifier")
	downloadToken := fs.String("download-token", "", "Edge package download token")
	output := fs.String("output", "", "Optional file path for writing onboarding artifacts (JSON)")
	format := fs.String("format", "tar", "Download format: tar or json")

	if err := fs.Parse(args); err != nil {
		return fmt.Errorf("parsing edge-package-download flags: %w", err)
	}

	cfg.CoreAPIURL = *coreURL
	cfg.APIKey = *apiKey
	cfg.BearerToken = *bearer
	cfg.EdgePackageID = *packageID
	cfg.EdgePackageDownloadToken = *downloadToken
	cfg.EdgePackageOutput = *output
	cfg.EdgePackageFormat = strings.ToLower(strings.TrimSpace(*format))

	return nil
}

// EdgePackageRevokeHandler handles flags for revoking onboarding packages.
type EdgePackageRevokeHandler struct{}

// Parse reads flags for the edge-package-revoke subcommand.
func (EdgePackageRevokeHandler) Parse(args []string, cfg *CmdConfig) error {
	fs := flag.NewFlagSet("edge-package-revoke", flag.ExitOnError)
	coreURL := fs.String("core-url", defaultCoreURL, "ServiceRadar core base URL")
	apiKey := fs.String("api-key", "", "API key for authenticating with core")
	bearer := fs.String("bearer", "", "Bearer token for authenticating with core")
	packageID := fs.String("id", "", "Edge package identifier")
	reason := fs.String("reason", "", "Optional revocation reason")

	if err := fs.Parse(args); err != nil {
		return fmt.Errorf("parsing edge-package-revoke flags: %w", err)
	}

	cfg.CoreAPIURL = *coreURL
	cfg.APIKey = *apiKey
	cfg.BearerToken = *bearer
	cfg.EdgePackageID = *packageID
	cfg.EdgePackageReason = *reason

	return nil
}

// EdgePackageTokenHandler handles flags for emitting structured onboarding tokens.
type EdgePackageTokenHandler struct{}

// Parse reads flags for the edge-package-token subcommand.
func (EdgePackageTokenHandler) Parse(args []string, cfg *CmdConfig) error {
	fs := flag.NewFlagSet("edge-package-token", flag.ExitOnError)
	coreURL := fs.String("core-url", defaultCoreURL, "ServiceRadar core base URL")
	packageID := fs.String("id", "", "Edge package identifier")
	downloadToken := fs.String("download-token", "", "Edge package download token")

	if err := fs.Parse(args); err != nil {
		return fmt.Errorf("parsing edge-package-token flags: %w", err)
	}

	cfg.CoreAPIURL = *coreURL
	cfg.EdgePackageID = *packageID
	cfg.EdgePackageDownloadToken = *downloadToken

	return nil
}

// EnrollHandler handles flags for the enroll command.
type EnrollHandler struct{}

// Parse reads flags for the enroll subcommand.
func (EnrollHandler) Parse(args []string, cfg *CmdConfig) error {
	fs := flag.NewFlagSet("enroll", flag.ExitOnError)
	defaults := platformEnrollDefaults()
	token := fs.String("token", "", "Enrollment token (edgepkg-v3 or collectorpkg-v2)")
	bundle := fs.String("collector-bundle", "", "Extracted collector bundle directory (requires --config-file, excludes --token)")
	coreURL := fs.String("core-url", "", "HTTPS Core API base URL override (otherwise uses the signed token URL)")
	apiKey := fs.String("api-key", "", "API key for authenticating with core (when provisioning gNMI collector packages)")
	bearer := fs.String("bearer", "", "Bearer token for authenticating with core (when provisioning gNMI collector packages)")
	hostIP := fs.String("host-ip", "", "Override detected host IP (agent enrollment only)")
	configPath := fs.String("config", defaults.ConfigPath, "Agent config path")
	configDir := fs.String("config-dir", defaults.ConfigDir, "Collector config directory")
	configFile := fs.String("config-file", "", "Expected collector config filename (primary file for --collector-bundle)")
	certDir := fs.String("cert-dir", defaults.CertDir, "Certificate directory")
	credsDir := fs.String("creds-dir", defaults.CredsDir, "Collector credentials directory")
	force := fs.Bool("force", false, "Replace existing configuration, certificates and credentials")
	caFile := fs.String("ca-file", "", "CA bundle path for verifying the core API TLS cert")
	output := fs.String("output", outputFormatText, "Output format for gNMI collector enrollment: text, json, or env")
	gnmiVals := addGNMIFlags(fs, "")

	if err := fs.Parse(args); err != nil {
		return fmt.Errorf("parsing enroll flags: %w", err)
	}

	fs.Visit(func(f *flag.Flag) {
		if f.Name == "config-dir" {
			cfg.EnrollConfigDirSet = true
		}
	})

	cfg.EnrollToken = *token
	cfg.EnrollCollectorBundle = *bundle
	cfg.EnrollCoreURL = *coreURL
	cfg.CoreAPIURL = strings.TrimSpace(*coreURL)
	cfg.APIKey = strings.TrimSpace(*apiKey)
	cfg.BearerToken = strings.TrimSpace(*bearer)
	cfg.EnrollHostIP = *hostIP
	cfg.EnrollConfigPath = *configPath
	cfg.EnrollConfigDir = *configDir
	cfg.EnrollConfigFile = *configFile
	cfg.EnrollCertDir = *certDir
	cfg.EnrollCredsDir = *credsDir
	cfg.EnrollForce = *force
	cfg.EnrollCAFile = *caFile
	cfg.GNMIOutputFormat = strings.ToLower(strings.TrimSpace(*output))
	applyGNMIFlags(fs, gnmiVals, cfg)

	return nil
}

// EdgeHandler handles multi-level `edge ...` commands.
type EdgeHandler struct{}

// Parse dispatches nested edge commands (currently only packages).
func (EdgeHandler) Parse(args []string, cfg *CmdConfig) error {
	if len(args) == 0 {
		return errEdgeCommandRequired
	}

	entity := strings.ToLower(strings.TrimSpace(args[0]))
	switch entity {
	case edgeCommandPackage, "packages":
		cfg.EdgeCommand = edgeCommandPackage
	default:
		return fmt.Errorf("%w: %s (expected package)", errEdgeUnknownResource, entity)
	}

	if len(args) < 2 {
		return errEdgePackageAction
	}

	action := strings.ToLower(strings.TrimSpace(args[1]))
	cfg.EdgePackageAction = action

	subArgs := args[2:]
	switch action {
	case "create":
		return parseEdgePackageCreateFlags(subArgs, cfg)
	case securityModeMTLS:
		// Shorthand for mTLS sysmon-osx create
		return parseEdgePackageCreateFlags(append([]string{
			"--component-type", "checker:sysmon-osx",
			"--metadata-json", `{"security_mode":"mtls"}`,
		}, subArgs...), cfg)
	case "list":
		return parseEdgePackageListFlags(subArgs, cfg)
	case "show":
		return parseEdgePackageShowFlags(subArgs, cfg)
	case "download":
		return (EdgePackageDownloadHandler{}).Parse(subArgs, cfg)
	case "revoke":
		return (EdgePackageRevokeHandler{}).Parse(subArgs, cfg)
	case "token":
		return (EdgePackageTokenHandler{}).Parse(subArgs, cfg)
	default:
		return fmt.Errorf("%w: %s", errEdgeUnknownAction, action)
	}
}

func parseEdgePackageCreateFlags(args []string, cfg *CmdConfig) error {
	fs := flag.NewFlagSet("edge package create", flag.ExitOnError)
	coreURL := fs.String("core-url", defaultCoreURL, "ServiceRadar core base URL")
	apiKey := fs.String("api-key", "", "API key for authenticating with core")
	bearer := fs.String("bearer", "", "Bearer token for authenticating with core")
	label := fs.String("label", "", "Display label for the package (required)")
	componentID := fs.String("component-id", "", "Optional component identifier (defaults to generated slug)")
	componentType := fs.String("component-type", "gateway", "Component type (gateway, agent, checker[:kind], gnmi-collector)")
	parentType := fs.String("parent-type", "", "Parent component type (gateway, agent, checker)")
	parentID := fs.String("parent-id", "", "Parent component identifier")
	gatewayID := fs.String("gateway-id", "", "Gateway identifier override")
	site := fs.String("site", "", "Optional site/location note")
	metadataJSON := fs.String("metadata-json", "", "Metadata JSON payload for endpoints")
	metadataFile := fs.String("metadata-file", "", "Path to metadata JSON on disk")
	checkerKind := fs.String("checker-kind", "", "Checker kind (used for component-type checker)")
	checkerConfig := fs.String("checker-config-json", "", "Checker-specific config JSON")
	notes := fs.String("notes", "", "Operator notes")
	datasvc := fs.String("datasvc-endpoint", "", "Datasvc/KV gRPC endpoint override")
	output := fs.String("output", "text", "Output format: text or json")
	joinTTL := fs.String("join-ttl", "", "Join token TTL (e.g., 30m, 4h)")
	downloadTTL := fs.String("download-ttl", "", "Download token TTL (e.g., 15m, 24h)")
	gnmiVals := addGNMIFlags(fs, "")

	if err := fs.Parse(args); err != nil {
		return fmt.Errorf("parsing edge package create flags: %w", err)
	}

	componentTypeExplicit := false
	fs.Visit(func(f *flag.Flag) {
		if f.Name == "component-type" {
			componentTypeExplicit = true
		}
	})

	cfg.CoreAPIURL = *coreURL
	cfg.APIKey = *apiKey
	cfg.BearerToken = *bearer
	cfg.EdgePackageLabel = *label
	cfg.EdgePackageComponentID = *componentID
	cfg.EdgePackageParentType = strings.ToLower(strings.TrimSpace(*parentType))
	cfg.EdgePackageParentID = strings.TrimSpace(*parentID)
	cfg.EdgePackageGatewayID = strings.TrimSpace(*gatewayID)
	cfg.EdgePackageSite = strings.TrimSpace(*site)
	cfg.EdgePackageNotes = *notes
	cfg.EdgePackageCheckerConfig = *checkerConfig
	cfg.EdgePackageDataSvc = strings.TrimSpace(*datasvc)
	cfg.EdgeOutputFormat = strings.ToLower(strings.TrimSpace(*output))
	applyGNMIFlags(fs, gnmiVals, cfg)

	if trimmed := strings.TrimSpace(*checkerKind); trimmed != "" {
		cfg.EdgePackageCheckerKind = trimmed
	}

	if err := loadMetadataPayload(metadataJSON, metadataFile, cfg); err != nil {
		return err
	}

	// Allow inlined metadata map to be used if provided via previous handler
	if len(cfg.EdgePackageMetadataMap) > 0 && strings.TrimSpace(cfg.EdgePackageMetadata) == "" {
		if err := loadMetadataPayload(nil, nil, cfg); err != nil {
			return err
		}
	}

	componentTypeValue := strings.ToLower(strings.TrimSpace(*componentType))
	if !componentTypeExplicit && isGNMICollectorType(cfg.CollectorType) {
		componentTypeValue = componentTypeGNMICollector
	}
	if componentTypeValue == "" {
		componentTypeValue = componentTypeGateway
	}
	checkerPrefix := componentTypeChecker + ":"
	switch {
	case isGNMICollectorType(componentTypeValue):
		componentTypeValue = componentTypeGNMICollector
		if cfg.CollectorType == "" {
			cfg.CollectorType = collectorTypeGNMI
		}
	case strings.HasPrefix(componentTypeValue, checkerPrefix):
		kind := strings.TrimSpace(componentTypeValue[len(checkerPrefix):])
		componentTypeValue = componentTypeChecker
		if cfg.EdgePackageCheckerKind == "" {
			cfg.EdgePackageCheckerKind = kind
		}
	case componentTypeValue != componentTypeGateway && componentTypeValue != componentTypeAgent && componentTypeValue != componentTypeChecker:
		if cfg.EdgePackageCheckerKind == "" {
			cfg.EdgePackageCheckerKind = componentTypeValue
		}
		componentTypeValue = componentTypeChecker
	}
	cfg.EdgePackageComponentType = componentTypeValue

	joinTTLSeconds, err := parseTTLSeconds(*joinTTL)
	if err != nil {
		return fmt.Errorf("invalid join-ttl: %w", err)
	}
	cfg.EdgeJoinTTLSeconds = joinTTLSeconds

	downloadTTLSeconds, err := parseTTLSeconds(*downloadTTL)
	if err != nil {
		return fmt.Errorf("invalid download-ttl: %w", err)
	}
	cfg.EdgeDownloadTTLSeconds = downloadTTLSeconds

	return nil
}

func parseEdgePackageListFlags(args []string, cfg *CmdConfig) error {
	fs := flag.NewFlagSet("edge package list", flag.ExitOnError)
	coreURL := fs.String("core-url", defaultCoreURL, "ServiceRadar core base URL")
	apiKey := fs.String("api-key", "", "API key for authenticating with core")
	bearer := fs.String("bearer", "", "Bearer token for authenticating with core")
	limit := fs.Int("limit", 50, "Maximum number of packages to return")
	gatewayID := fs.String("gateway-id", "", "Filter by gateway identifier")
	parentID := fs.String("parent-id", "", "Filter by parent identifier")
	componentID := fs.String("component-id", "", "Filter by component identifier")
	output := fs.String("output", "text", "Output format: text or json")

	var statuses stringSliceFlag
	fs.Var(&statuses, "status", "Filter by status (repeatable)")

	var types stringSliceFlag
	fs.Var(&types, "component-type", "Filter by component type (repeatable)")

	if err := fs.Parse(args); err != nil {
		return fmt.Errorf("parsing edge package list flags: %w", err)
	}

	cfg.CoreAPIURL = *coreURL
	cfg.APIKey = *apiKey
	cfg.BearerToken = *bearer
	cfg.EdgePackageLimit = *limit
	cfg.EdgePackageGatewayFilter = strings.TrimSpace(*gatewayID)
	cfg.EdgePackageParentFilter = strings.TrimSpace(*parentID)
	cfg.EdgePackageComponentFilter = strings.TrimSpace(*componentID)
	cfg.EdgePackageStatuses = append([]string(nil), statuses...)
	cfg.EdgePackageTypes = append([]string(nil), types...)
	cfg.EdgeOutputFormat = strings.ToLower(strings.TrimSpace(*output))

	return nil
}

func parseEdgePackageShowFlags(args []string, cfg *CmdConfig) error {
	fs := flag.NewFlagSet("edge package show", flag.ExitOnError)
	coreURL := fs.String("core-url", defaultCoreURL, "ServiceRadar core base URL")
	apiKey := fs.String("api-key", "", "API key for authenticating with core")
	bearer := fs.String("bearer", "", "Bearer token for authenticating with core")
	id := fs.String("id", "", "Edge package identifier")
	output := fs.String("output", "text", "Output format: text or json")
	reissue := fs.Bool("reissue-token", false, "Emit a signed edgepkg-v3 token using --download-token")
	downloadToken := fs.String("download-token", "", "Download token to encode when --reissue-token is set")

	if err := fs.Parse(args); err != nil {
		return fmt.Errorf("parsing edge package show flags: %w", err)
	}

	cfg.CoreAPIURL = *coreURL
	cfg.APIKey = *apiKey
	cfg.BearerToken = *bearer
	cfg.EdgePackageID = *id
	cfg.EdgeOutputFormat = strings.ToLower(strings.TrimSpace(*output))
	cfg.EdgePackageReissueToken = *reissue
	cfg.EdgePackageDownloadToken = *downloadToken

	return nil
}

func loadMetadataPayload(rawJSON, path *string, cfg *CmdConfig) error {
	metadata := strings.TrimSpace(*rawJSON)
	if metadata == "" && path != nil && strings.TrimSpace(*path) != "" {
		data, err := os.ReadFile(strings.TrimSpace(*path))
		if err != nil {
			return fmt.Errorf("read metadata file: %w", err)
		}
		metadata = strings.TrimSpace(string(data))
	}
	if metadata != "" && !json.Valid([]byte(metadata)) {
		return errMetadataJSONInvalid
	}
	cfg.EdgePackageMetadata = metadata
	return nil
}

func parseTTLSeconds(raw string) (int, error) {
	raw = strings.TrimSpace(raw)
	if raw == "" {
		return 0, nil
	}
	duration, err := time.ParseDuration(raw)
	if err != nil {
		return 0, err
	}
	if duration <= 0 {
		return 0, errDurationNotPositive
	}
	return int(duration.Seconds()), nil
}

// AdminHandler handles multi-level `admin ...` commands.
type AdminHandler struct{}

// Parse dispatches nested admin commands.
func (AdminHandler) Parse(args []string, cfg *CmdConfig) error {
	if len(args) == 0 {
		return errAdminResourceRequired
	}

	resource := strings.ToLower(strings.TrimSpace(args[0]))
	cfg.AdminCommand = resource

	switch resource {
	case "nats":
		return (AdminNatsHandler{}).Parse(args[1:], cfg)
	default:
		return ErrUnknownAdminResource(resource)
	}
}

// GenerateTLSHandler handles flags for the generate-tls subcommand
type GenerateTLSHandler struct{}

// Parse processes the command-line arguments for the generate-tls subcommand.
func (GenerateTLSHandler) Parse(args []string, cfg *CmdConfig) error {
	fs := flag.NewFlagSet("generate-tls", flag.ExitOnError)
	ips := fs.String("ip", "", "IP addresses for the certificates (comma-separated)")
	certDir := fs.String("cert-dir", "/etc/serviceradar/certs", "where to store ServiceRadar certificates")
	addIPs := fs.Bool("add-ips", false, "add IPs to existing certificates")
	nonInteractive := fs.Bool("non-interactive", false, "run in non-interactive mode (use 127.0.0.1)")
	components := fs.String("component", "", "Comma-separated list of components to generate certificates for")

	if err := fs.Parse(args); err != nil {
		return fmt.Errorf("parsing generate-tls flags: %w", err)
	}

	cfg.IPS = *ips
	cfg.CertDir = *certDir
	cfg.AddIPs = *addIPs
	cfg.NonInteractive = *nonInteractive

	if *components != "" {
		cfg.Components = strings.Split(*components, ",")
	}

	return nil
}
