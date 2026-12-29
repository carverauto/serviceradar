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
	"context"
	"flag"
	"fmt"
	"strings"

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
		switch f.Name {
		case "replicas":
			cfg.GNMIReplicasExplicit = true
		case collectorConfigDirFlag:
			// Rendering writes files only when the operator requests a directory.
			cfg.EnrollConfigDirSet = true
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
	addCollectorDirectoryFlags(fs, cfg, defaults)
	configFile := fs.String("config-file", "", "Collector config filename override")
	force := fs.Bool("force", false, "Overwrite existing config/certs instead of skipping or backing them up")
	caFile := fs.String("ca-file", "", "CA bundle path for verifying the core API TLS cert")
	output := fs.String("output", outputFormatText, "Output format: text, json, or env")

	if err := fs.Parse(args); err != nil {
		return fmt.Errorf("parsing %s flags: %w", cmdName, err)
	}

	cfg.CoreAPIURL = strings.TrimSpace(*coreURL)
	cfg.EnrollCoreURL = strings.TrimSpace(*coreURL)
	cfg.APIKey = strings.TrimSpace(*apiKey)
	cfg.BearerToken = strings.TrimSpace(*bearer)
	cfg.EnrollToken = strings.TrimSpace(*token)
	applyGNMIFlags(fs, gnmiVals, cfg)
	cfg.EnrollConfigFile = *configFile
	cfg.EnrollForce = *force
	cfg.EnrollCAFile = *caFile
	cfg.GNMIOutputFormat = strings.ToLower(strings.TrimSpace(*output))

	return nil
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
