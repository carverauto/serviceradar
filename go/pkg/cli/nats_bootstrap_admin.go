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
	"flag"
	"fmt"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"time"
)

// Sentinel errors for per-agent / per-partition credential generation. These
// satisfy err113 by giving callers stable wrap targets to inspect with
// errors.Is rather than matching dynamic error strings.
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
