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

package cli

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"time"

	"github.com/carverauto/serviceradar/go/pkg/edgeonboarding"
)

const (
	collectorCommandEnroll = "enroll"
	collectorCommandRender = "render"
	collectorCommandCreate = "create"

	collectorTypeGNMI          = "gnmi"
	collectorTypeGNMICollector = "gnmi-collector"

	targetNATSHub       = "hub"
	targetNATSLocalLeaf = "local-leaf"

	defaultGNMIDesiredBucket    = "serviceradar-gnmi-desired"
	defaultGNMILeaseBucket      = "gnmi_block_leases"
	defaultGNMILeaseBlocks      = 128
	defaultGNMIHubNATSURL       = "tls://nats:4222"
	defaultGNMILocalLeafNATSURL = "tls://127.0.0.1:4222"
	defaultGNMIPoolID           = "pool-hub-01"
	defaultGNMIPartition        = "default"

	gnmiRedeemSubject      = "serviceradar.control.gnmi.credentials.redeem"
	gnmiProbeSubjectPrefix = "serviceradar.control.gnmi.probe."
	gnmiEnvFilename        = "gnmi-collector.env"
	gnmiConfigFilename     = "gnmi-collector.json"
	outputFormatEnv        = "env"
)

// GNMINATSSecurityConfig defines mTLS file paths for serviceradar-gnmi-collector.
type GNMINATSSecurityConfig struct {
	Mode     string `json:"mode"`
	CAFile   string `json:"ca_file"`
	CertFile string `json:"cert_file"`
	KeyFile  string `json:"key_file"`
}

// GNMIReplicaConfig is the rendered configuration for a single gNMI collector replica.
type GNMIReplicaConfig struct {
	PoolID          string                 `json:"pool_id"`
	ReplicaID       string                 `json:"replica_id"`
	TargetNATS      string                 `json:"target_nats"`
	EdgeSite        string                 `json:"edge_site,omitempty"`
	EdgeSiteID      string                 `json:"edge_site_id,omitempty"`
	Partition       string                 `json:"partition"`
	NATSURL         string                 `json:"nats_url"`
	NATSDomain      string                 `json:"nats_domain,omitempty"`
	NATSCredsFile   string                 `json:"nats_creds_file"`
	NATSSecurity    GNMINATSSecurityConfig `json:"nats_security"`
	DesiredBucket   string                 `json:"desired_bucket"`
	LeaseBucket     string                 `json:"lease_bucket"`
	LeaseBlocks     int                    `json:"lease_blocks"`
	ProbeSubject    string                 `json:"probe_subject"`
	RedeemSubject   string                 `json:"redeem_subject"`
	HAPair          bool                   `json:"ha_pair"`
	Replicas        int                    `json:"replicas"`
	PackageID       string                 `json:"package_id,omitempty"`
	EnrollmentToken string                 `json:"enrollment_token,omitempty"`
}

// GNMIReplicaBundle pairs rendered config/env files for one replica.
type GNMIReplicaBundle struct {
	Config     GNMIReplicaConfig `json:"config"`
	EnvContent string            `json:"env_content"`
	EnvPath    string            `json:"env_path,omitempty"`
	ConfigPath string            `json:"config_path,omitempty"`
}

// GNMIPoolBundle holds the complete rendered pool bundle for one or more replicas.
type GNMIPoolBundle struct {
	CollectorType string              `json:"collector_type"`
	PoolID        string              `json:"pool_id"`
	TargetNATS    string              `json:"target_nats"`
	EdgeSite      string              `json:"edge_site,omitempty"`
	EdgeSiteID    string              `json:"edge_site_id,omitempty"`
	NATSURL       string              `json:"nats_url"`
	NATSDomain    string              `json:"nats_domain,omitempty"`
	DesiredBucket string              `json:"desired_bucket"`
	LeaseBucket   string              `json:"lease_bucket"`
	LeaseBlocks   int                 `json:"lease_blocks"`
	HAPair        bool                `json:"ha_pair"`
	ReplicaCount  int                 `json:"replicas"`
	Replicas      []GNMIReplicaBundle `json:"replica_bundles"`
}

// CollectorHandler handles multi-level `collector ...` subcommands.
type CollectorHandler struct{}

// Parse parses arguments for `srctl collector <action> [flags]`.
func (CollectorHandler) Parse(args []string, cfg *CmdConfig) error {
	if len(args) == 0 {
		return errCollectorActionRequired
	}

	action := strings.ToLower(strings.TrimSpace(args[0]))
	cfg.CollectorCommand = action

	subArgs := args[1:]
	switch action {
	case collectorCommandEnroll, collectorCommandRender, collectorCommandCreate:
		return parseCollectorFlags("collector "+action, subArgs, cfg)
	default:
		return fmt.Errorf("%w: %s", errCollectorUnknownAction, action)
	}
}

type gnmiFlagValues struct {
	collectorType *string
	poolID        *string
	replicaID     *string
	targetNATS    *string
	edgeSite      *string
	natsURL       *string
	haPair        *bool
	replicas      *int
	desiredBucket *string
	leaseBucket   *string
	partition     *string
}

func addGNMIFlags(fs *flag.FlagSet, defaultCollectorType string) *gnmiFlagValues {
	return &gnmiFlagValues{
		collectorType: fs.String("collector-type", defaultCollectorType, "Collector type (gnmi, gnmi-collector, flowgger, trapd, netflow, sflow, otel, falcosidekick, bmp)"),
		poolID:        fs.String("pool-id", "", "Collector pool identifier (e.g., pool-edge-01)"),
		replicaID:     fs.String("replica-id", "", "Collector replica identifier (or prefix when --replicas > 1)"),
		targetNATS:    fs.String("target-nats", targetNATSHub, "Target NATS topology: hub or local-leaf"),
		edgeSite:      fs.String("edge-site", "", "Edge site ID or slug (required when --target-nats local-leaf)"),
		natsURL:       fs.String("nats-url", "", "Explicit NATS server URL override"),
		haPair:        fs.Bool("ha-pair", false, "Emit an active-active 2-replica HA pair (shorthand for --replicas 2)"),
		replicas:      fs.Int("replicas", 1, "Number of collector replicas in the pool"),
		desiredBucket: fs.String("desired-bucket", defaultGNMIDesiredBucket, "NATS KV desired-state bucket name"),
		leaseBucket:   fs.String("lease-bucket", defaultGNMILeaseBucket, "NATS KV 128-block lease bucket name"),
		partition:     fs.String("partition", defaultGNMIPartition, "ServiceRadar partition identifier"),
	}
}

func applyGNMIFlags(fs *flag.FlagSet, vals *gnmiFlagValues, cfg *CmdConfig) {
	fs.Visit(func(f *flag.Flag) {
		if f.Name == "replicas" {
			cfg.GNMIReplicasExplicit = true
		}
	})
	cfg.CollectorType = strings.TrimSpace(*vals.collectorType)
	cfg.GNMIPoolID = strings.TrimSpace(*vals.poolID)
	cfg.GNMIReplicaID = strings.TrimSpace(*vals.replicaID)
	cfg.GNMITargetNATS = strings.TrimSpace(*vals.targetNATS)
	cfg.GNMIEdgeSite = strings.TrimSpace(*vals.edgeSite)
	cfg.GNMINATSURL = strings.TrimSpace(*vals.natsURL)
	cfg.GNMIHAPair = *vals.haPair
	cfg.GNMIReplicas = *vals.replicas
	cfg.GNMIDesiredBucket = strings.TrimSpace(*vals.desiredBucket)
	cfg.GNMILeaseBucket = strings.TrimSpace(*vals.leaseBucket)
	cfg.GNMIPartition = strings.TrimSpace(*vals.partition)
}

func parseCollectorFlags(cmdName string, args []string, cfg *CmdConfig) error {
	fs := flag.NewFlagSet(cmdName, flag.ExitOnError)
	defaults := platformEnrollDefaults()

	coreURL := fs.String("core-url", "", "HTTPS Core API base URL")
	apiKey := fs.String("api-key", "", "API key for authenticating with core")
	bearer := fs.String("bearer", "", "Bearer token for authenticating with core")
	token := fs.String("token", "", "Enrollment token (collectorpkg-v2)")
	gnmiVals := addGNMIFlags(fs, collectorTypeGNMI)
	configDir := fs.String("config-dir", defaults.ConfigDir, "Collector config directory")
	configFile := fs.String("config-file", "", "Collector config filename override")
	certDir := fs.String("cert-dir", defaults.CertDir, "Certificate directory")
	credsDir := fs.String("creds-dir", defaults.CredsDir, "Collector credentials directory")
	force := fs.Bool("force", false, "Overwrite existing config/certs instead of skipping or backing them up")
	caFile := fs.String("ca-file", "", "CA bundle path for verifying the core API TLS cert")
	output := fs.String("output", outputFormatText, "Output format: text, json, or env")

	if err := fs.Parse(args); err != nil {
		return fmt.Errorf("parsing %s flags: %w", cmdName, err)
	}

	fs.Visit(func(f *flag.Flag) {
		if f.Name == "config-dir" {
			cfg.EnrollConfigDirSet = true
		}
	})

	cfg.CoreAPIURL = strings.TrimSpace(*coreURL)
	cfg.EnrollCoreURL = strings.TrimSpace(*coreURL)
	cfg.APIKey = strings.TrimSpace(*apiKey)
	cfg.BearerToken = strings.TrimSpace(*bearer)
	cfg.EnrollToken = strings.TrimSpace(*token)
	applyGNMIFlags(fs, gnmiVals, cfg)
	cfg.EnrollConfigDir = *configDir
	cfg.EnrollConfigFile = *configFile
	cfg.EnrollCertDir = *certDir
	cfg.EnrollCredsDir = *credsDir
	cfg.EnrollForce = *force
	cfg.EnrollCAFile = *caFile
	cfg.GNMIOutputFormat = strings.ToLower(strings.TrimSpace(*output))

	return nil
}

// RunCollectorCommand dispatches `srctl collector ...` commands.
func RunCollectorCommand(cfg *CmdConfig) error {
	switch cfg.CollectorCommand {
	case collectorCommandEnroll:
		return runCollectorEnroll(cfg)
	case collectorCommandRender:
		return runCollectorRender(cfg)
	case collectorCommandCreate:
		return runCollectorCreate(cfg)
	default:
		return fmt.Errorf("%w: %s", errCollectorUnknownAction, cfg.CollectorCommand)
	}
}

func runCollectorEnroll(cfg *CmdConfig) error {
	if isGNMICollectorType(cfg.CollectorType) {
		return runGNMIEnroll(cfg)
	}
	return RunEnroll(cfg)
}

func runCollectorRender(cfg *CmdConfig) error {
	if !isGNMICollectorType(cfg.CollectorType) {
		return fmt.Errorf("%w: %q", errCollectorUnsupportedRender, cfg.CollectorType)
	}
	bundle, err := buildGNMIPoolBundle(cfg, "", "")
	if err != nil {
		return err
	}
	if cfg.EnrollConfigDirSet {
		if err := writeGNMIPoolBundle(bundle, cfg.EnrollConfigDir, cfg.EnrollForce); err != nil {
			return err
		}
	}
	return printGNMIPoolBundle(bundle, cfg.GNMIOutputFormat)
}

func runCollectorCreate(cfg *CmdConfig) error {
	if !isGNMICollectorType(cfg.CollectorType) {
		return fmt.Errorf("%w: %q", errCollectorUnsupportedCreate, cfg.CollectorType)
	}
	if strings.TrimSpace(cfg.APIKey) == "" && strings.TrimSpace(cfg.BearerToken) == "" {
		return errCollectorAuthRequired
	}
	return runGNMIProvisionAndRender(cfg)
}

func runGNMIEnroll(cfg *CmdConfig) error {
	bundle, err := buildGNMIPoolBundle(cfg, "", "")
	if err != nil {
		return err
	}

	token := strings.TrimSpace(cfg.EnrollToken)
	if cfg.EnrollCollectorBundle != "" {
		if token != "" {
			return errEnrollSource
		}
		if strings.TrimSpace(cfg.EnrollConfigFile) == "" {
			return errEnrollBundleConfig
		}
		logf := func(format string, args ...interface{}) {
			fmt.Printf(format+"\n", args...)
		}
		opts := edgeonboarding.CollectorEnrollOptions{
			ConfigDir:     cfg.EnrollConfigDir,
			ConfigFile:    cfg.EnrollConfigFile,
			CertsDir:      cfg.EnrollCertDir,
			CredsDir:      cfg.EnrollCredsDir,
			SkipOverwrite: !cfg.EnrollForce,
			Logf:          logf,
		}
		if err := edgeonboarding.InstallCollectorBundle(cfg.EnrollCollectorBundle, opts); err != nil {
			return err
		}
		if err := writeGNMIPoolBundle(bundle, defaultIfEmptyCLI(cfg.EnrollConfigDir, platformEnrollDefaults().ConfigDir), cfg.EnrollForce); err != nil {
			return err
		}
		return printGNMIPoolBundle(bundle, cfg.GNMIOutputFormat)
	}

	if token != "" {
		client, clientErr := edgeonboarding.BuildHTTPClient(cfg.EnrollCAFile)
		if clientErr != nil {
			return clientErr
		}
		logf := func(format string, args ...interface{}) {
			fmt.Printf(format+"\n", args...)
		}
		opts := edgeonboarding.CollectorEnrollOptions{
			Token:         token,
			BaseURL:       cfg.EnrollCoreURL,
			ConfigDir:     cfg.EnrollConfigDir,
			ConfigFile:    cfg.EnrollConfigFile,
			CertsDir:      cfg.EnrollCertDir,
			CredsDir:      cfg.EnrollCredsDir,
			HTTPClient:    client,
			SkipOverwrite: !cfg.EnrollForce,
			Logf:          logf,
		}
		if err := edgeonboarding.EnrollCollectorFromToken(context.Background(), opts); err != nil {
			return err
		}
		if err := writeGNMIPoolBundle(bundle, defaultIfEmptyCLI(cfg.EnrollConfigDir, platformEnrollDefaults().ConfigDir), cfg.EnrollForce); err != nil {
			return err
		}
		return printGNMIPoolBundle(bundle, cfg.GNMIOutputFormat)
	}

	if strings.TrimSpace(cfg.APIKey) != "" || strings.TrimSpace(cfg.BearerToken) != "" {
		return runGNMIProvisionAndRender(cfg)
	}

	if cfg.EnrollConfigDirSet {
		if err := writeGNMIPoolBundle(bundle, cfg.EnrollConfigDir, cfg.EnrollForce); err != nil {
			return err
		}
	}

	return printGNMIPoolBundle(bundle, cfg.GNMIOutputFormat)
}

func runGNMIProvisionAndRender(cfg *CmdConfig) error {
	coreURL := normaliseCoreURL(firstNonEmpty(cfg.EnrollCoreURL, cfg.CoreAPIURL))
	cfg.CoreAPIURL = coreURL

	prelim, err := buildGNMIPoolBundle(cfg, "", "")
	if err != nil {
		return err
	}

	var resolvedSiteID string
	var resolvedNATSURL string
	if prelim.TargetNATS == targetNATSLocalLeaf {
		site, lookupErr := lookupEdgeSite(cfg, coreURL, prelim.EdgeSite)
		if lookupErr != nil {
			return lookupErr
		}
		resolvedSiteID = site.ID
		if site.NatsLeafURL != "" {
			resolvedNATSURL = site.NatsLeafURL
		} else if site.LeafServer != nil && site.LeafServer.ClientURL != "" {
			resolvedNATSURL = site.LeafServer.ClientURL
		}
	}

	bundle, err := buildGNMIPoolBundle(cfg, resolvedSiteID, resolvedNATSURL)
	if err != nil {
		return err
	}

	for i := range bundle.Replicas {
		pkgResp, createErr := createGNMICollectorPackage(cfg, coreURL, &bundle.Replicas[i].Config)
		if createErr != nil {
			return createErr
		}
		bundle.Replicas[i].Config.PackageID = pkgResp.ID
		bundle.Replicas[i].Config.EnrollmentToken = pkgResp.EnrollmentToken
		bundle.Replicas[i].EnvContent = renderGNMIEnvContent(&bundle.Replicas[i].Config)
	}

	if cfg.EnrollConfigDirSet {
		if err := writeGNMIPoolBundle(bundle, cfg.EnrollConfigDir, cfg.EnrollForce); err != nil {
			return err
		}
	}

	return printGNMIPoolBundle(bundle, cfg.GNMIOutputFormat)
}

func isGNMICollectorType(raw string) bool {
	switch strings.ToLower(strings.TrimSpace(raw)) {
	case collectorTypeGNMI, collectorTypeGNMICollector:
		return true
	default:
		return false
	}
}

func normalizeGNMIOutputFormat(raw string) (string, error) {
	format := strings.ToLower(strings.TrimSpace(raw))
	switch format {
	case "", outputFormatText:
		return outputFormatText, nil
	case outputFormatJSON:
		return outputFormatJSON, nil
	case outputFormatEnv:
		return outputFormatEnv, nil
	default:
		return "", errGNMIInvalidOutputFormat
	}
}

func resolveGNMIReplicas(haPair bool, replicas int, replicasExplicit bool) (int, bool, error) {
	if replicasExplicit && replicas < 1 {
		return 0, false, errGNMIReplicasInvalid
	}
	if haPair && replicasExplicit && replicas != 2 {
		return 0, false, errGNMIHAPairReplicasConflict
	}
	if haPair {
		return 2, true, nil
	}
	if !replicasExplicit && replicas <= 0 {
		return 1, false, nil
	}
	if replicas <= 0 {
		return 1, false, nil
	}
	return replicas, replicas == 2, nil
}

func buildGNMIPoolBundle(cfg *CmdConfig, resolvedSiteID, resolvedNATSURL string) (*GNMIPoolBundle, error) {
	if _, err := normalizeGNMIOutputFormat(cfg.GNMIOutputFormat); err != nil {
		return nil, err
	}

	targetNATS := strings.ToLower(strings.TrimSpace(cfg.GNMITargetNATS))
	if targetNATS == "" {
		targetNATS = targetNATSHub
	}
	if targetNATS != targetNATSHub && targetNATS != targetNATSLocalLeaf {
		return nil, fmt.Errorf("%w: %q (expected hub or local-leaf)", errGNMIInvalidTargetNATS, targetNATS)
	}

	edgeSite := strings.TrimSpace(cfg.GNMIEdgeSite)
	if targetNATS == targetNATSLocalLeaf && edgeSite == "" {
		return nil, errGNMIEdgeSiteRequired
	}
	if targetNATS == targetNATSHub && edgeSite != "" {
		return nil, errGNMIEdgeSiteRequiresLeaf
	}
	if edgeSite != "" && !isSafeSubjectToken(edgeSite) {
		return nil, fmt.Errorf("%w: %q", errGNMIInvalidIdentifier, edgeSite)
	}

	replicaCount, isHA, err := resolveGNMIReplicas(cfg.GNMIHAPair, cfg.GNMIReplicas, cfg.GNMIReplicasExplicit)
	if err != nil {
		return nil, err
	}

	poolID := strings.TrimSpace(cfg.GNMIPoolID)
	if poolID == "" {
		if targetNATS == targetNATSLocalLeaf {
			poolID = "pool-" + edgeSite
		} else {
			poolID = defaultGNMIPoolID
		}
	}
	if !isSafeSubjectToken(poolID) {
		return nil, fmt.Errorf("%w: %q", ErrPoolIDInvalidSubject, poolID)
	}

	replicaBase := strings.TrimSpace(cfg.GNMIReplicaID)
	if replicaBase != "" && !isSafeSubjectToken(replicaBase) {
		return nil, fmt.Errorf("%w: %q", errGNMIInvalidIdentifier, replicaBase)
	}

	partition := defaultIfEmptyCLI(cfg.GNMIPartition, defaultGNMIPartition)
	if !isSafeSubjectToken(partition) {
		return nil, fmt.Errorf("%w: %q", ErrPartitionIDInvalidSubject, partition)
	}

	desiredBucket := defaultIfEmptyCLI(cfg.GNMIDesiredBucket, defaultGNMIDesiredBucket)
	if !isSafeSubjectToken(desiredBucket) {
		return nil, fmt.Errorf("%w: %q", errGNMIInvalidIdentifier, desiredBucket)
	}
	leaseBucket := defaultIfEmptyCLI(cfg.GNMILeaseBucket, defaultGNMILeaseBucket)
	if !isSafeSubjectToken(leaseBucket) {
		return nil, fmt.Errorf("%w: %q", errGNMIInvalidIdentifier, leaseBucket)
	}

	natsURL := strings.TrimSpace(cfg.GNMINATSURL)
	if natsURL == "" {
		natsURL = strings.TrimSpace(resolvedNATSURL)
	}
	if natsURL == "" {
		if targetNATS == targetNATSLocalLeaf {
			natsURL = defaultGNMILocalLeafNATSURL
		} else {
			natsURL = defaultGNMIHubNATSURL
		}
	}
	if strings.ContainsAny(natsURL, " \t\r\n") {
		return nil, fmt.Errorf("%w: %q", errGNMIInvalidNATSURL, natsURL)
	}

	var natsDomain string
	if targetNATS == targetNATSLocalLeaf {
		domainSource := edgeSite
		if strings.TrimSpace(resolvedSiteID) != "" {
			domainSource = strings.TrimSpace(resolvedSiteID)
		}
		natsDomain = jetstreamDomainForEdgeSite(domainSource)
	}

	defaults := platformEnrollDefaults()
	certDir := defaultIfEmptyCLI(cfg.EnrollCertDir, defaults.CertDir)
	credsDir := defaultIfEmptyCLI(cfg.EnrollCredsDir, defaults.CredsDir)
	credsFile := filepath.Join(credsDir, "nats-collector.creds")

	security := GNMINATSSecurityConfig{
		Mode:     securityModeMTLS,
		CAFile:   filepath.Join(certDir, "ca-chain.pem"),
		CertFile: filepath.Join(certDir, "collector.pem"),
		KeyFile:  filepath.Join(certDir, "collector-key.pem"),
	}

	replicas := make([]GNMIReplicaBundle, 0, replicaCount)
	for i := 1; i <= replicaCount; i++ {
		repID := replicaIDForIndex(poolID, replicaBase, i, replicaCount)
		repCfg := GNMIReplicaConfig{
			PoolID:        poolID,
			ReplicaID:     repID,
			TargetNATS:    targetNATS,
			EdgeSite:      edgeSite,
			EdgeSiteID:    strings.TrimSpace(resolvedSiteID),
			Partition:     partition,
			NATSURL:       natsURL,
			NATSDomain:    natsDomain,
			NATSCredsFile: credsFile,
			NATSSecurity:  security,
			DesiredBucket: desiredBucket,
			LeaseBucket:   leaseBucket,
			LeaseBlocks:   defaultGNMILeaseBlocks,
			ProbeSubject:  gnmiProbeSubjectPrefix + poolID,
			RedeemSubject: gnmiRedeemSubject,
			HAPair:        isHA,
			Replicas:      replicaCount,
		}
		replicas = append(replicas, GNMIReplicaBundle{
			Config:     repCfg,
			EnvContent: renderGNMIEnvContent(&repCfg),
		})
	}

	return &GNMIPoolBundle{
		CollectorType: collectorTypeGNMICollector,
		PoolID:        poolID,
		TargetNATS:    targetNATS,
		EdgeSite:      edgeSite,
		EdgeSiteID:    strings.TrimSpace(resolvedSiteID),
		NATSURL:       natsURL,
		NATSDomain:    natsDomain,
		DesiredBucket: desiredBucket,
		LeaseBucket:   leaseBucket,
		LeaseBlocks:   defaultGNMILeaseBlocks,
		HAPair:        isHA,
		ReplicaCount:  replicaCount,
		Replicas:      replicas,
	}, nil
}

func replicaIDForIndex(poolID, replicaBase string, index, total int) string {
	if total == 1 && replicaBase != "" {
		return replicaBase
	}
	base := replicaBase
	if base == "" {
		base = poolID
	}
	return fmt.Sprintf("%s-%02d", base, index)
}

func jetstreamDomainForEdgeSite(siteID string) string {
	return "edge_" + strings.ReplaceAll(strings.TrimSpace(siteID), "-", "")
}

func renderGNMIEnvContent(cfg *GNMIReplicaConfig) string {
	var b strings.Builder
	b.WriteString("# Generated by srctl for serviceradar-gnmi-collector\n")
	fmt.Fprintf(&b, "SERVICERADAR_GNMI_POOL_ID=%s\n", cfg.PoolID)
	fmt.Fprintf(&b, "SERVICERADAR_GNMI_REPLICA_ID=%s\n", cfg.ReplicaID)
	fmt.Fprintf(&b, "SERVICERADAR_GNMI_TARGET_NATS=%s\n", cfg.TargetNATS)
	if cfg.EdgeSite != "" {
		fmt.Fprintf(&b, "SERVICERADAR_GNMI_EDGE_SITE=%s\n", cfg.EdgeSite)
	}
	if cfg.EdgeSiteID != "" {
		fmt.Fprintf(&b, "SERVICERADAR_GNMI_EDGE_SITE_ID=%s\n", cfg.EdgeSiteID)
	}
	fmt.Fprintf(&b, "SERVICERADAR_GNMI_PARTITION=%s\n", cfg.Partition)
	fmt.Fprintf(&b, "SERVICERADAR_GNMI_NATS_URL=%s\n", cfg.NATSURL)
	if cfg.NATSDomain != "" {
		fmt.Fprintf(&b, "SERVICERADAR_GNMI_NATS_DOMAIN=%s\n", cfg.NATSDomain)
	}
	fmt.Fprintf(&b, "SERVICERADAR_GNMI_NATS_CREDS_FILE=%s\n", cfg.NATSCredsFile)
	fmt.Fprintf(&b, "SERVICERADAR_GNMI_NATS_CA_FILE=%s\n", cfg.NATSSecurity.CAFile)
	fmt.Fprintf(&b, "SERVICERADAR_GNMI_NATS_CERT_FILE=%s\n", cfg.NATSSecurity.CertFile)
	fmt.Fprintf(&b, "SERVICERADAR_GNMI_NATS_KEY_FILE=%s\n", cfg.NATSSecurity.KeyFile)
	fmt.Fprintf(&b, "SERVICERADAR_GNMI_DESIRED_BUCKET=%s\n", cfg.DesiredBucket)
	fmt.Fprintf(&b, "SERVICERADAR_GNMI_LEASE_BUCKET=%s\n", cfg.LeaseBucket)
	fmt.Fprintf(&b, "SERVICERADAR_GNMI_LEASE_BLOCKS=%d\n", cfg.LeaseBlocks)
	fmt.Fprintf(&b, "SERVICERADAR_GNMI_PROBE_SUBJECT=%s\n", cfg.ProbeSubject)
	fmt.Fprintf(&b, "SERVICERADAR_GNMI_REDEEM_SUBJECT=%s\n", cfg.RedeemSubject)
	fmt.Fprintf(&b, "SERVICERADAR_GNMI_HA_PAIR=%t\n", cfg.HAPair)
	fmt.Fprintf(&b, "SERVICERADAR_GNMI_REPLICAS=%d\n", cfg.Replicas)
	if cfg.PackageID != "" {
		fmt.Fprintf(&b, "SERVICERADAR_GNMI_PACKAGE_ID=%s\n", cfg.PackageID)
	}
	return b.String()
}

func writeGNMIPoolBundle(bundle *GNMIPoolBundle, configDir string, force bool) error {
	baseDir := strings.TrimSpace(configDir)
	if baseDir == "" {
		baseDir = platformEnrollDefaults().ConfigDir
	}

	multi := len(bundle.Replicas) > 1
	for i := range bundle.Replicas {
		targetDir := baseDir
		if multi {
			targetDir = filepath.Join(baseDir, bundle.Replicas[i].Config.ReplicaID)
		}
		if err := os.MkdirAll(targetDir, 0o755); err != nil {
			return fmt.Errorf("create gNMI config dir %s: %w", targetDir, err)
		}

		envPath := filepath.Join(targetDir, gnmiEnvFilename)
		cfgPath := filepath.Join(targetDir, gnmiConfigFilename)

		if !force {
			if err := ensureFileAbsent(envPath); err != nil {
				return err
			}
			if err := ensureFileAbsent(cfgPath); err != nil {
				return err
			}
		}

		cfgBytes, err := json.MarshalIndent(bundle.Replicas[i].Config, "", "  ")
		if err != nil {
			return fmt.Errorf("encode gNMI collector config: %w", err)
		}
		cfgBytes = append(cfgBytes, '\n')

		if err := writeFileAtomic(envPath, []byte(bundle.Replicas[i].EnvContent), 0o644); err != nil {
			return fmt.Errorf("write %s: %w", envPath, err)
		}
		if err := writeFileAtomic(cfgPath, cfgBytes, 0o644); err != nil {
			return fmt.Errorf("write %s: %w", cfgPath, err)
		}

		bundle.Replicas[i].EnvPath = envPath
		bundle.Replicas[i].ConfigPath = cfgPath
	}

	return nil
}

func ensureFileAbsent(path string) error {
	if _, err := os.Lstat(path); err == nil {
		return fmt.Errorf("%w: %s (pass --force to overwrite)", errGNMIBundleFileExists, path)
	} else if !errors.Is(err, os.ErrNotExist) {
		return fmt.Errorf("check %s: %w", path, err)
	}
	return nil
}

func printGNMIPoolBundle(bundle *GNMIPoolBundle, format string) error {
	normalized, err := normalizeGNMIOutputFormat(format)
	if err != nil {
		return err
	}

	switch normalized {
	case outputFormatJSON:
		data, err := json.MarshalIndent(bundle, "", "  ")
		if err != nil {
			return fmt.Errorf("encode gNMI bundle output: %w", err)
		}
		fmt.Println(string(data))
		return nil
	case outputFormatEnv:
		for i, rep := range bundle.Replicas {
			if i > 0 {
				fmt.Println()
			}
			fmt.Print(rep.EnvContent)
		}
		return nil
	default:
		fmt.Printf("gNMI Collector Pool Bundle\n")
		fmt.Printf("==========================\n")
		fmt.Printf("Pool ID        : %s\n", bundle.PoolID)
		fmt.Printf("Target NATS    : %s\n", bundle.TargetNATS)
		if bundle.EdgeSite != "" {
			fmt.Printf("Edge Site      : %s\n", bundle.EdgeSite)
		}
		if bundle.NATSDomain != "" {
			fmt.Printf("JetStream Dom. : %s\n", bundle.NATSDomain)
		}
		fmt.Printf("NATS URL       : %s\n", bundle.NATSURL)
		fmt.Printf("Desired Bucket : %s\n", bundle.DesiredBucket)
		fmt.Printf("Lease Bucket   : %s (%d blocks)\n", bundle.LeaseBucket, bundle.LeaseBlocks)
		fmt.Printf("HA Pair        : %t (%d replica(s))\n", bundle.HAPair, bundle.ReplicaCount)
		for _, rep := range bundle.Replicas {
			fmt.Printf("\nReplica %s:\n", rep.Config.ReplicaID)
			if rep.Config.PackageID != "" {
				fmt.Printf("  Package ID   : %s\n", rep.Config.PackageID)
			}
			if rep.Config.EnrollmentToken != "" {
				fmt.Printf("  Enroll Token : %s\n", rep.Config.EnrollmentToken)
			}
			if rep.EnvPath != "" {
				fmt.Printf("  Env File     : %s\n", rep.EnvPath)
			}
			if rep.ConfigPath != "" {
				fmt.Printf("  Config File  : %s\n", rep.ConfigPath)
			}
		}
		return nil
	}
}

type edgeSiteAPIItem struct {
	ID          string `json:"id"`
	Name        string `json:"name"`
	Slug        string `json:"slug"`
	NatsLeafURL string `json:"nats_leaf_url"`
	LeafServer  *struct {
		ClientURL string `json:"client_url"`
	} `json:"leaf_server,omitempty"`
}

type edgeSiteListAPIResponse struct {
	Data []edgeSiteAPIItem `json:"data"`
}

type collectorCreateAPIResponse struct {
	ID              string `json:"id"`
	EnrollmentToken string `json:"enrollment_token"`
}

func lookupEdgeSite(cfg *CmdConfig, coreURL, query string) (*edgeSiteAPIItem, error) {
	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()

	endpoint := strings.TrimRight(coreURL, "/") + "/api/admin/edge-sites"
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, endpoint, nil)
	if err != nil {
		return nil, fmt.Errorf("create edge-sites request: %w", err)
	}
	req.Header.Set("Accept", "application/json")
	applyAuthHeaders(req, cfg)

	client, err := collectorAPIClient(cfg)
	if err != nil {
		return nil, err
	}
	resp, err := client.Do(req)
	if err != nil {
		return nil, fmt.Errorf("request edge-sites: %w", err)
	}
	defer func() { _ = resp.Body.Close() }()

	if resp.StatusCode != http.StatusOK {
		msg := readErrorBody(resp.Body)
		if msg == "" {
			msg = resp.Status
		}
		return nil, fmt.Errorf("%w: %s", errCoreAPIError, msg)
	}

	var list edgeSiteListAPIResponse
	if err := json.NewDecoder(resp.Body).Decode(&list); err != nil {
		return nil, fmt.Errorf("decode edge-sites response: %w", err)
	}

	for i := range list.Data {
		item := &list.Data[i]
		if item.ID == query || item.Slug == query || item.Name == query {
			return item, nil
		}
	}

	return nil, fmt.Errorf("%w: %q", errGNMIEdgeSiteNotFound, query)
}

func createGNMICollectorPackage(cfg *CmdConfig, coreURL string, rep *GNMIReplicaConfig) (*collectorCreateAPIResponse, error) {
	overrides := map[string]interface{}{
		"pool_id":        rep.PoolID,
		"replica_id":     rep.ReplicaID,
		"target_nats":    rep.TargetNATS,
		"desired_bucket": rep.DesiredBucket,
		"lease_bucket":   rep.LeaseBucket,
		"lease_blocks":   rep.LeaseBlocks,
		"ha_pair":        rep.HAPair,
		"replicas":       rep.Replicas,
		"partition":      rep.Partition,
	}
	if rep.EdgeSite != "" {
		overrides["edge_site"] = rep.EdgeSite
	}
	if rep.NATSDomain != "" {
		overrides["nats_domain"] = rep.NATSDomain
	}

	payload := map[string]interface{}{
		"collector_type":   collectorTypeGNMI,
		"site":             rep.Partition,
		"hostname":         rep.ReplicaID,
		"config_overrides": overrides,
	}
	if rep.EdgeSiteID != "" {
		payload["edge_site_id"] = rep.EdgeSiteID
	}

	body, err := json.Marshal(payload)
	if err != nil {
		return nil, fmt.Errorf("encode collector create request: %w", err)
	}

	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()

	endpoint := strings.TrimRight(coreURL, "/") + "/api/admin/collectors"
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, endpoint, bytes.NewReader(body))
	if err != nil {
		return nil, fmt.Errorf("create collector package request: %w", err)
	}
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("Accept", "application/json")
	applyAuthHeaders(req, cfg)

	client, err := collectorAPIClient(cfg)
	if err != nil {
		return nil, err
	}
	resp, err := client.Do(req)
	if err != nil {
		return nil, fmt.Errorf("request collector create: %w", err)
	}
	defer func() { _ = resp.Body.Close() }()

	if resp.StatusCode != http.StatusCreated && resp.StatusCode != http.StatusOK {
		msg := readErrorBody(resp.Body)
		if msg == "" {
			msg = resp.Status
		}
		return nil, fmt.Errorf("%w: %s", errCoreAPIError, msg)
	}

	var result collectorCreateAPIResponse
	if err := json.NewDecoder(resp.Body).Decode(&result); err != nil {
		return nil, fmt.Errorf("decode collector create response: %w", err)
	}
	return &result, nil
}

func collectorAPIClient(cfg *CmdConfig) (*http.Client, error) {
	if strings.TrimSpace(cfg.EnrollCAFile) != "" {
		return edgeonboarding.BuildHTTPClient(cfg.EnrollCAFile)
	}
	return newHTTPClient(), nil
}

func mergeGNMIEdgePackageMetadata(existing interface{}, bundle *GNMIPoolBundle) (string, error) {
	meta := make(map[string]interface{})
	if raw, ok := existing.(string); ok && strings.TrimSpace(raw) != "" {
		if err := json.Unmarshal([]byte(raw), &meta); err != nil {
			return "", fmt.Errorf("parse metadata_json: %w", err)
		}
	}

	setIfMissing(meta, "collector_type", collectorTypeGNMICollector)
	setIfMissing(meta, "pool_id", bundle.PoolID)
	setIfMissing(meta, "target_nats", bundle.TargetNATS)
	setIfMissing(meta, "nats_url", bundle.NATSURL)
	setIfMissing(meta, "desired_bucket", bundle.DesiredBucket)
	setIfMissing(meta, "lease_bucket", bundle.LeaseBucket)
	setIfMissing(meta, "lease_blocks", bundle.LeaseBlocks)
	setIfMissing(meta, "ha_pair", bundle.HAPair)
	setIfMissing(meta, "replicas", bundle.ReplicaCount)
	if bundle.EdgeSite != "" {
		setIfMissing(meta, "edge_site", bundle.EdgeSite)
	}
	if bundle.NATSDomain != "" {
		setIfMissing(meta, "nats_domain", bundle.NATSDomain)
	}

	encoded, err := json.Marshal(meta)
	if err != nil {
		return "", fmt.Errorf("encode metadata_json: %w", err)
	}
	return string(encoded), nil
}

func setIfMissing(m map[string]interface{}, key string, value interface{}) {
	if _, exists := m[key]; !exists {
		m[key] = value
	}
}

func defaultIfEmptyCLI(value, fallback string) string {
	if trimmed := strings.TrimSpace(value); trimmed != "" {
		return trimmed
	}
	return fallback
}

func firstNonEmpty(values ...string) string {
	for _, value := range values {
		if trimmed := strings.TrimSpace(value); trimmed != "" {
			return trimmed
		}
	}
	return ""
}
