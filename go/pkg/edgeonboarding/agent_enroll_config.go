package edgeonboarding

import (
	"encoding/json"
	"fmt"
	"net"
	"os"
	"runtime"
	"strings"
)

func updateAgentConfig(configJSON []byte, hostIPOverride, certDirOverride string) ([]byte, string, error) {
	var config map[string]interface{}
	if err := json.Unmarshal(configJSON, &config); err != nil {
		return nil, "", fmt.Errorf("parse config.json: %w", err)
	}

	certDir := defaultAgentCertDir
	if gatewaySecurity, ok := config["gateway_security"].(map[string]interface{}); ok {
		if dir, ok := gatewaySecurity["cert_dir"].(string); ok && strings.TrimSpace(dir) != "" {
			certDir = strings.TrimSpace(dir)
		}
	}

	if strings.TrimSpace(certDirOverride) != "" {
		certDir = strings.TrimSpace(certDirOverride)
		if gatewaySecurity, ok := config["gateway_security"].(map[string]interface{}); ok {
			gatewaySecurity["cert_dir"] = certDir
			config["gateway_security"] = gatewaySecurity
		}
	}

	if hostIPOverride == "" {
		hostIPOverride = detectHostIP()
	}

	if hostIPOverride != "" {
		if value, ok := config["host_ip"].(string); !ok || value == "" || value == "PLACEHOLDER_HOST_IP" {
			config["host_ip"] = hostIPOverride
		}
	}

	updated, err := json.MarshalIndent(config, "", "  ")
	if err != nil {
		return nil, "", fmt.Errorf("serialize agent config: %w", err)
	}

	return updated, certDir, nil
}

func resolveAgentOverridesPath(path, configPath string) string {
	return agentOverridesPathFor(runtime.GOOS, path, configPath)
}

// agentOverridesPathFor keeps the overrides beside the agent config on Windows,
// where there is no /etc and no systemd EnvironmentFile to read it from.
func agentOverridesPathFor(goos, path, configPath string) string {
	if strings.TrimSpace(path) != "" {
		return strings.TrimSpace(path)
	}

	if goos == "windows" && strings.TrimSpace(configPath) != "" {
		dir := configPath[:strings.LastIndexAny(configPath, `\/`)+1]
		return dir + "kv-overrides.env"
	}

	return defaultAgentOverridesPath
}

// resolveAgentNATSCredsPath returns the legacy credential location to inspect
// during migration. It is never used as an installation destination.
func resolveAgentNATSCredsPath(path string) string {
	if strings.TrimSpace(path) == "" {
		return defaultAgentNATSCredsPath
	}

	return strings.TrimSpace(path)
}

func stripLegacyAgentNATSConfig(configJSON []byte) ([]byte, error) {
	var next map[string]interface{}
	if err := json.Unmarshal(configJSON, &next); err != nil {
		return nil, fmt.Errorf("parse updated agent config: %w", err)
	}

	delete(next, agentConfigKeyNATSCredsFile)
	delete(next, agentConfigKeyNATSURL)

	updated, err := json.MarshalIndent(next, "", "  ")
	if err != nil {
		return nil, fmt.Errorf("serialize agent config: %w", err)
	}

	return updated, nil
}

func legacyAgentNATSCredsCandidates(live map[string]interface{}, configuredPath string) []string {
	raw := []string{configuredPath, stringConfigValue(live, agentConfigKeyNATSCredsFile)}
	seen := make(map[string]struct{}, len(raw))
	candidates := make([]string, 0, len(raw))
	for _, path := range raw {
		path = strings.TrimSpace(path)
		if path == "" {
			continue
		}
		if _, ok := seen[path]; ok {
			continue
		}
		seen[path] = struct{}{}
		candidates = append(candidates, path)
	}
	return candidates
}

func backupLegacyAgentNATSCreds(configPath, configuredPath string, logf func(string, ...interface{})) error {
	live, err := readAgentConfigMap(configPath)
	if err != nil {
		return err
	}

	for _, path := range legacyAgentNATSCredsCandidates(live, configuredPath) {
		exists, err := existingDestinationFile(path, errAgentDestinationInvalid)
		if err != nil {
			return err
		}
		if !exists {
			continue
		}

		backupPath, err := backupFile(path)
		if err != nil {
			return err
		}
		if logf != nil && backupPath != "" {
			logf("Legacy agent NATS creds backed up to %s", backupPath)
		}
	}

	return nil
}

func readAgentConfigMap(path string) (map[string]interface{}, error) {
	if strings.TrimSpace(path) == "" {
		return nil, nil
	}

	data, err := os.ReadFile(path)
	if err != nil {
		if os.IsNotExist(err) {
			return nil, nil
		}

		return nil, fmt.Errorf("read existing agent config: %w", err)
	}

	var config map[string]interface{}
	if err := json.Unmarshal(data, &config); err != nil {
		return nil, fmt.Errorf("parse existing agent config: %w", err)
	}

	return config, nil
}

func stringConfigValue(config map[string]interface{}, key string) string {
	if len(config) == 0 {
		return ""
	}

	value, ok := config[key].(string)
	if !ok {
		return ""
	}

	return strings.TrimSpace(value)
}

func extractEnvOverrides(content []byte) map[string]string {
	updates := make(map[string]string)

	for _, line := range strings.Split(string(content), "\n") {
		line = strings.TrimSpace(line)
		if line == "" || strings.HasPrefix(line, "#") {
			continue
		}

		key, value, ok := strings.Cut(line, "=")
		if !ok {
			continue
		}

		key = strings.TrimSpace(key)
		value = strings.TrimSpace(value)
		if key == "" {
			continue
		}

		if isProtectedAgentOverrideKey(key) {
			continue
		}

		updates[key] = value
	}

	return updates
}

func isProtectedAgentOverrideKey(key string) bool {
	switch key {
	case releasePublicKeyEnv,
		"SERVICERADAR_AGENT_UPDATER",
		"SERVICERADAR_AGENT_RUNTIME_ROOT",
		"SERVICERADAR_AGENT_SEED_BINARY":
		return true
	default:
		return false
	}
}

func writeAgentOverrides(path string, updates map[string]string) error {
	if len(updates) == 0 {
		return nil
	}

	existing, err := os.ReadFile(path)
	if err != nil && !os.IsNotExist(err) {
		return fmt.Errorf("read agent overrides: %w", err)
	}

	merged := mergeEnvOverrides(existing, updates)
	if err := writeFileAtomic(path, merged, 0644); err != nil {
		return fmt.Errorf("write agent overrides: %w", err)
	}

	return nil
}

func mergeEnvOverrides(existing []byte, updates map[string]string) []byte {
	if len(updates) == 0 {
		return append([]byte(nil), existing...)
	}

	lines := strings.Split(string(existing), "\n")
	output := make([]string, 0, len(lines)+len(updates))
	remaining := make(map[string]string, len(updates))

	for key, value := range updates {
		remaining[key] = value
	}

	for _, line := range lines {
		if line == "" {
			continue
		}

		trimmed := strings.TrimSpace(line)
		if trimmed == "" || strings.HasPrefix(trimmed, "#") {
			output = append(output, line)
			continue
		}

		key, _, ok := strings.Cut(line, "=")
		key = strings.TrimSpace(key)
		if !ok || key == "" {
			output = append(output, line)
			continue
		}

		if replacement, exists := remaining[key]; exists {
			output = append(output, fmt.Sprintf("%s=%s", key, replacement))
			delete(remaining, key)
			continue
		}

		output = append(output, line)
	}

	for key, value := range remaining {
		output = append(output, fmt.Sprintf("%s=%s", key, value))
	}

	if len(output) == 0 {
		return nil
	}

	return []byte(strings.Join(output, "\n") + "\n")
}

func detectHostIP() string {
	ifaces, err := net.Interfaces()
	if err != nil {
		return ""
	}

	for _, iface := range ifaces {
		if iface.Flags&net.FlagUp == 0 || iface.Flags&net.FlagLoopback != 0 {
			continue
		}
		addrs, err := iface.Addrs()
		if err != nil {
			continue
		}
		for _, addr := range addrs {
			ip := extractIPv4(addr)
			if ip != "" {
				return ip
			}
		}
	}
	return ""
}

func extractIPv4(addr net.Addr) string {
	switch v := addr.(type) {
	case *net.IPNet:
		return ipv4String(v.IP)
	case *net.IPAddr:
		return ipv4String(v.IP)
	default:
		return ""
	}
}

func ipv4String(ip net.IP) string {
	if ip == nil {
		return ""
	}
	ip = ip.To4()
	if ip == nil || ip.IsLoopback() {
		return ""
	}
	return ip.String()
}
