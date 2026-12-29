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
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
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
