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
	"strings"

	tea "github.com/charmbracelet/bubbletea"
)

// RunUpdateGateway handles the update-gateway subcommand.
func RunUpdateGateway(cfg *CmdConfig) error {
	if err := validateGatewayFile(cfg.GatewayFile); err != nil {
		return err
	}

	if cfg.EnableAllOnInit {
		return enableAllCheckers(cfg.GatewayFile, cfg.Agent)
	}

	if err := validateServiceType(cfg.ServiceType); err != nil {
		return err
	}

	// Normalize service type
	normalizedType := normalizeServiceType(cfg.ServiceType)

	// Validate action
	if err := validateAction(cfg.Action); err != nil {
		return err
	}

	// Prepare configuration
	serviceName := getServiceName(cfg.ServiceName, normalizedType)

	serviceDetails, err := getServiceDetails(cfg.ServiceDetails, normalizedType, serviceName)
	if err != nil {
		return fmt.Errorf("failed to determine service details: %w", err)
	}

	// Execute action
	if cfg.Action == actionAdd {
		return addChecker(cfg.GatewayFile, cfg.Agent, normalizedType, serviceName, serviceDetails, cfg.ServicePort)
	}

	return removeChecker(cfg.GatewayFile, cfg.Agent, normalizedType, serviceName)
}

// validateGatewayFile checks if the gateway file is specified.
func validateGatewayFile(gatewayFile string) error {
	if gatewayFile == "" {
		return errRequiresGatewayFile
	}

	return nil
}

// validateServiceType checks if the service type is provided.
func validateServiceType(serviceType string) error {
	if serviceType == "" {
		return errServiceTypeRequired
	}

	return nil
}

// validateAction checks if the action is supported.
func validateAction(action string) error {
	if action != actionAdd && action != actionRemove {
		return errUnsupportedAction
	}

	return nil
}

// getServiceName returns the service name, defaulting to the service type if not provided.
func getServiceName(serviceName, serviceType string) string {
	if serviceName == "" {
		return serviceType
	}

	return serviceName
}

// getServiceDetails determines the service details based on the service type.
func getServiceDetails(details, serviceType, serviceName string) (string, error) {
	if details != "" {
		return details, nil
	}

	// Get local IP address, default to localhost if unavailable
	ip, err := getLocalIP()
	if err != nil {
		ip = defaultIPAddress
	}

	// Check for default port in the defaultPorts map
	if port, ok := getDefaultPorts()[serviceType]; ok {
		return ip + port, nil
	}

	switch serviceType {
	case typeProcess:
		return serviceName, nil
	case typePort:
		return "127.0.0.1:22", nil
	case typeICMP:
		return "1.1.1.1", nil
	default:
		return "", fmt.Errorf("%w: %s", errNoDefaultDetails, serviceType)
	}
}

// writeGatewayConfig writes the updated configuration back to the file.
func writeGatewayConfig(gatewayFile string, config *GatewayConfig) error {
	updatedData, err := json.MarshalIndent(config, "", "    ")
	if err != nil {
		return fmt.Errorf("%w: %w", errUpdatingGatewayConfig, err)
	}

	if err := os.WriteFile(gatewayFile, updatedData, defaultFilePerms); err != nil {
		return fmt.Errorf("%w: %w", errUpdatingGatewayConfig, err)
	}

	fmt.Printf("Successfully updated %s\n", gatewayFile)
	fmt.Println("Remember to restart the ServiceRadar gateway service:")
	fmt.Println("  systemctl restart serviceradar-agent-gateway")

	return nil
}

// RunUpdateConfig handles the update-config subcommand.
func RunUpdateConfig(configFile, adminHash, dbPasswordFile string) error {
	if configFile == "" {
		return errRequiresFileAndHash
	}

	if adminHash == "" && dbPasswordFile == "" {
		return errRequiresFileAndHash
	}

	if err := updateConfig(configFile, adminHash, dbPasswordFile); err != nil {
		return fmt.Errorf("%w: %s", errUpdatingConfig, err.Error())
	}

	fmt.Printf("Successfully updated %s\n", configFile)

	return nil
}

// RunGenerateTLS handles the generate-tls subcommand.
func RunGenerateTLS(cfg *CmdConfig) error {
	return GenerateTLSCerts(cfg)
}

// RunGenerateJWTKeys handles the generate-jwt-keys subcommand.
func RunGenerateJWTKeysCmd(cfg *CmdConfig) error { // distinct name to avoid collision
	return RunGenerateJWTKeys(cfg)
}

// RunBcryptNonInteractive handles non-interactive bcrypt generation.
func RunBcryptNonInteractive(args []string) error {
	password, err := getPasswordInput(args)
	if err != nil {
		return fmt.Errorf("reading password: %w", err)
	}

	hash, err := generateBcryptNonInteractive(password, defaultCost)
	if err != nil {
		return fmt.Errorf("generating bcrypt hash: %w", err)
	}

	fmt.Println(hash)

	return nil
}

// RunInteractive runs the TUI for interactive mode.
func RunInteractive() error {
	p := tea.NewProgram(initialModel(), tea.WithAltScreen())
	_, err := p.Run()

	return err
}

func getPasswordInput(args []string) (string, error) {
	if len(args) > 0 {
		return strings.Join(args, " "), nil
	}

	if !IsInputFromTerminal() {
		data, err := os.ReadFile("/dev/stdin")
		if err != nil {
			return "", err
		}

		return strings.TrimSpace(string(data)), nil
	}

	return "", nil
}

// IsInputFromTerminal determines if input is coming from a terminal or being piped/redirected.
func IsInputFromTerminal() bool {
	fileInfo, _ := os.Stdin.Stat()

	return (fileInfo.Mode() & os.ModeCharDevice) != 0
}

// updateConfig updates the core.json file with a new admin bcrypt hash and/or database password while preserving
// duration fields in string format.
// updateConfig updates the core.json file with a new admin bcrypt hash and/or database password.
func updateConfig(configFile, adminHash, dbPasswordFile string) error {
	// Read and parse the existing config file
	configMap, err := readConfigFile(configFile)
	if err != nil {
		return err
	}

	// Update admin hash if provided
	if adminHash != "" {
		updateAdminHash(configMap, adminHash)
	}

	// Update database password if provided
	if dbPasswordFile != "" {
		if err := updateDatabasePassword(configMap, dbPasswordFile); err != nil {
			return fmt.Errorf("failed to update database password: %w", err)
		}
	}

	// Write the updated config back to the file
	if err := writeConfigFile(configFile, configMap); err != nil {
		return err
	}

	return nil
}

// readConfigFile reads and parses the core.json config file into a map.
func readConfigFile(configFile string) (map[string]interface{}, error) {
	data, err := os.ReadFile(configFile)
	if err != nil {
		return nil, fmt.Errorf("%w %s: %w", errConfigReadFailed, configFile, err)
	}

	var configMap map[string]interface{}

	if err := json.Unmarshal(data, &configMap); err != nil {
		return nil, fmt.Errorf("%w: %w", errInvalidAuthFormat, err)
	}

	return configMap, nil
}

// updateAdminHash updates the admin bcrypt hash in the config map.
func updateAdminHash(configMap map[string]interface{}, adminHash string) {
	// Ensure auth object exists
	auth, ok := configMap["auth"].(map[string]interface{})
	if !ok {
		auth = make(map[string]interface{})
		configMap["auth"] = auth
	}

	// Ensure local_users object exists
	localUsers, ok := auth["local_users"].(map[string]interface{})
	if !ok {
		localUsers = make(map[string]interface{})
		auth["local_users"] = localUsers
	}

	// Update admin hash
	localUsers["admin"] = adminHash
}

// updateDatabasePassword updates the database password in the config map.
func updateDatabasePassword(configMap map[string]interface{}, dbPasswordFile string) error {
	// Read password from file
	password, err := extractPasswordFromFile(dbPasswordFile)
	if err != nil {
		return err
	}

	// Ensure database object exists
	database, ok := configMap["database"].(map[string]interface{})
	if !ok {
		database = make(map[string]interface{})
		configMap["database"] = database
	}

	// Update database password
	database["password"] = password

	return nil
}

// extractPasswordFromFile reads and extracts the password from the password file.
func extractPasswordFromFile(dbPasswordFile string) (string, error) {
	data, err := os.ReadFile(dbPasswordFile)
	if err != nil {
		return "", fmt.Errorf("failed to read database password file %s: %w", dbPasswordFile, err)
	}

	// Extract password (assuming format: "Generated password: <password>")
	passwordLines := strings.Split(strings.TrimSpace(string(data)), "\n")
	for _, line := range passwordLines {
		if strings.HasPrefix(line, "Generated password:") {
			return strings.TrimSpace(strings.TrimPrefix(line, "Generated password:")), nil
		}
	}

	return "", fmt.Errorf("%w: %s", errCantExtractPassword, dbPasswordFile)
}

// writeConfigFile writes the config map back to the file.
func writeConfigFile(configFile string, configMap map[string]interface{}) error {
	updatedData, err := json.MarshalIndent(configMap, "", "    ")
	if err != nil {
		return fmt.Errorf("%w: %w", errConfigMarshalFailed, err)
	}

	if err := os.WriteFile(configFile, updatedData, defaultFilePerms); err != nil {
		return fmt.Errorf("%w %s: %w", errConfigWriteFailed, configFile, err)
	}

	return nil
}
