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
	"fmt"
	"os"
	"path/filepath"
	"strings"

	"github.com/carverauto/serviceradar/go/pkg/edgeonboarding"
	"github.com/carverauto/serviceradar/go/pkg/nats/accounts"
)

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
	coreCredsPath              string
	flowCollectorCredsPath     string
	logCollectorCredsPath      string
	trapdCredsPath             string
	bmpCollectorCredsPath      string
	gnmiCollectorCredsPath     string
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

	if err := writeCollectorCredentials(platformAccount, platformResult.AccountSeed, paths); err != nil {
		return err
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
		"core_creds_path":                paths.coreCredsPath,
		"flow_collector_creds_path":      paths.flowCollectorCredsPath,
		"log_collector_creds_path":       paths.logCollectorCredsPath,
		"trapd_creds_path":               paths.trapdCredsPath,
		"bmp_collector_creds_path":       paths.bmpCollectorCredsPath,
		"gnmi_collector_creds_path":      paths.gnmiCollectorCredsPath,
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
	if paths.coreCredsPath != "" {
		fmt.Printf("Core Creds             : %s\n", paths.coreCredsPath)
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
