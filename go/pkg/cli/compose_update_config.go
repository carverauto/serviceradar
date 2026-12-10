package cli

import (
	"crypto/rand"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"os"
	"path/filepath"
	"strconv"
	"strings"

	"golang.org/x/crypto/bcrypt"
)

const (
	defaultComposeCertDir      = "/etc/serviceradar/certs"
	defaultComposeAuthDir      = "/etc/serviceradar/auth"
	defaultComposeAdminDir     = "/etc/serviceradar/admin"
	defaultComposeConfigDir    = "/etc/serviceradar/config"
	defaultComposeTemplatePath = "/config/core.docker.json"
)

// ComposeUpdateConfigHandler handles flags for the compose-update-config subcommand.
type ComposeUpdateConfigHandler struct{}

// Parse processes command-line arguments for compose-update-config.
func (ComposeUpdateConfigHandler) Parse(args []string, _ *CmdConfig) error {
	fs := flag.NewFlagSet("compose-update-config", flag.ContinueOnError)
	return fs.Parse(args)
}

// ComposeUpdateOptions holds directories and environment lookup for compose config bootstrapping.
type ComposeUpdateOptions struct {
	CertDir      string
	AuthDir      string
	AdminDir     string
	ConfigDir    string
	TemplatePath string
	LookupEnv    func(string) (string, bool)
}

// RunComposeUpdateConfig replaces docker/compose/update-config.sh with a native distroless Go command.
func RunComposeUpdateConfig() error {
	return runComposeUpdateConfig(ComposeUpdateOptions{
		CertDir:      defaultComposeCertDir,
		AuthDir:      defaultComposeAuthDir,
		AdminDir:     defaultComposeAdminDir,
		ConfigDir:    defaultComposeConfigDir,
		TemplatePath: defaultComposeTemplatePath,
		LookupEnv:    os.LookupEnv,
	})
}

func envOrDefault(lookup func(string) (string, bool), key, fallback string) string {
	if lookup == nil {
		return fallback
	}
	if val, ok := lookup(key); ok && strings.TrimSpace(val) != "" {
		return strings.TrimSpace(val)
	}
	return fallback
}

func isTruthyEnv(val string) bool {
	switch strings.ToLower(strings.TrimSpace(val)) {
	case "1", "true", "yes", "y", "on":
		return true
	default:
		return false
	}
}

func randomHexBytes(n int) (string, error) {
	buf := make([]byte, n)
	if _, err := rand.Read(buf); err != nil {
		return "", err
	}
	return hex.EncodeToString(buf), nil
}

func randomBase64Bytes(n int) (string, error) {
	buf := make([]byte, n)
	if _, err := rand.Read(buf); err != nil {
		return "", err
	}
	return base64.StdEncoding.EncodeToString(buf), nil
}

func moveLegacySecret(src, dest string) error {
	if _, err := os.Stat(src); err != nil {
		return nil
	}
	if _, err := os.Stat(dest); err == nil {
		return nil
	}
	if err := os.MkdirAll(filepath.Dir(dest), 0o700); err != nil {
		return err
	}
	if err := os.Rename(src, dest); err == nil {
		return nil
	}
	// Cross-device fallback (e.g., separate Docker volumes).
	data, err := os.ReadFile(src)
	if err != nil {
		return err
	}
	if err := os.WriteFile(dest, data, 0o600); err != nil {
		return err
	}
	return os.Remove(src)
}

func removeFileIfExists(path string) {
	_ = os.Remove(path)
}

func composeCopyFile(src, dest string, mode os.FileMode) error {
	data, err := os.ReadFile(src)
	if err != nil {
		return err
	}
	return composeWriteFileAtomic(dest, data, mode)
}

func composeWriteFileAtomic(dest string, data []byte, mode os.FileMode) error {
	tmp := dest + ".tmp"
	if err := os.WriteFile(tmp, data, mode); err != nil {
		return err
	}
	if err := os.Chmod(tmp, mode); err != nil {
		_ = os.Remove(tmp)
		return err
	}
	return os.Rename(tmp, dest)
}

func ensureMapField(parent map[string]any, key string) map[string]any {
	if existing, ok := parent[key].(map[string]any); ok {
		return existing
	}
	m := map[string]any{}
	parent[key] = m
	return m
}

func runComposeUpdateConfig(opts ComposeUpdateOptions) error {
	lookup := opts.LookupEnv
	if lookup == nil {
		lookup = os.LookupEnv
	}

	coreConfigPath := filepath.Join(opts.ConfigDir, "core.json")
	checkersDir := filepath.Join(opts.ConfigDir, "checkers")
	jwtSecretFile := filepath.Join(opts.AuthDir, "jwt-secret")
	apiKeyFile := filepath.Join(opts.AuthDir, "api-key")
	adminPasswordFile := filepath.Join(opts.AdminDir, "admin-password")
	adminPasswordHashFile := filepath.Join(opts.AuthDir, "admin-password-hash")
	edgeKeyFile := filepath.Join(opts.AuthDir, "edge-onboarding.key")

	forceRegen := isTruthyEnv(envOrDefault(lookup, "FORCE_REGENERATE_CONFIG", "false"))
	edgeEndpoint := envOrDefault(lookup, "EDGE_DEFAULT_CHECKER_ENDPOINT", envOrDefault(lookup, "SYSMON_VM_ADDRESS", ""))
	edgeSecMode := envOrDefault(lookup, "EDGE_DEFAULT_CHECKER_SECURITY_MODE", envOrDefault(lookup, "SYSMON_VM_SECURITY_MODE", ""))
	cnpgHost := envOrDefault(lookup, "CNPG_HOST", "cnpg")
	cnpgPortStr := envOrDefault(lookup, "CNPG_PORT", "5432")
	cnpgPort, err := strconv.Atoi(cnpgPortStr)
	if err != nil {
		return fmt.Errorf("invalid CNPG_PORT %q: %w", cnpgPortStr, err)
	}
	cnpgDB := envOrDefault(lookup, "CNPG_DATABASE", "serviceradar")
	cnpgUser := envOrDefault(lookup, "CNPG_USERNAME", "serviceradar")
	cnpgPassword := envOrDefault(lookup, "CNPG_PASSWORD", "serviceradar")
	cnpgSSLMode := envOrDefault(lookup, "CNPG_SSL_MODE", "verify-full")

	if pwdFile := envOrDefault(lookup, "CNPG_PASSWORD_FILE", ""); pwdFile != "" {
		if raw, readErr := os.ReadFile(pwdFile); readErr == nil {
			cnpgPassword = strings.TrimRight(string(raw), "\r\n")
		}
	}

	for _, dir := range []string{opts.ConfigDir, checkersDir} {
		if err := os.MkdirAll(dir, 0o755); err != nil {
			return fmt.Errorf("create dir %s: %w", dir, err)
		}
	}
	for _, dir := range []string{opts.AuthDir, opts.AdminDir} {
		if err := os.MkdirAll(dir, 0o700); err != nil {
			return fmt.Errorf("create dir %s: %w", dir, err)
		}
		if err := os.Chmod(dir, 0o700); err != nil {
			return fmt.Errorf("chmod dir %s: %w", dir, err)
		}
	}

	if _, statErr := os.Stat(coreConfigPath); errors.Is(statErr, os.ErrNotExist) || forceRegen {
		if err := composeCopyFile(opts.TemplatePath, coreConfigPath, 0o644); err != nil {
			return fmt.Errorf("seed core.json from %s: %w", opts.TemplatePath, err)
		}
	}

	legacyPairs := [][2]string{
		{filepath.Join(opts.CertDir, "jwt-secret"), jwtSecretFile},
		{filepath.Join(opts.CertDir, "api-key"), apiKeyFile},
		{filepath.Join(opts.CertDir, "admin-password-hash"), adminPasswordHashFile},
		{filepath.Join(opts.CertDir, "edge-onboarding.key"), edgeKeyFile},
		{filepath.Join(opts.CertDir, "admin-password"), adminPasswordFile},
		{filepath.Join(opts.CertDir, "password.txt"), adminPasswordFile},
	}
	for _, pair := range legacyPairs {
		if err := moveLegacySecret(pair[0], pair[1]); err != nil {
			return fmt.Errorf("migrate legacy secret %s: %w", pair[0], err)
		}
	}

	if _, err := os.Stat(jwtSecretFile); errors.Is(err, os.ErrNotExist) {
		secret, genErr := randomHexBytes(32)
		if genErr != nil {
			return fmt.Errorf("generate jwt secret: %w", genErr)
		}
		if err := composeWriteFileAtomic(jwtSecretFile, []byte(secret), 0o600); err != nil {
			return fmt.Errorf("write jwt secret: %w", err)
		}
	}

	if _, err := os.Stat(apiKeyFile); errors.Is(err, os.ErrNotExist) {
		key, genErr := randomHexBytes(32)
		if genErr != nil {
			return fmt.Errorf("generate api key: %w", genErr)
		}
		if err := composeWriteFileAtomic(apiKeyFile, []byte(key), 0o600); err != nil {
			return fmt.Errorf("write api key: %w", err)
		}
	}

	if _, err := os.Stat(adminPasswordFile); errors.Is(err, os.ErrNotExist) {
		pwd, genErr := randomBase64Bytes(12)
		if genErr != nil {
			return fmt.Errorf("generate admin password: %w", genErr)
		}
		if err := composeWriteFileAtomic(adminPasswordFile, []byte(pwd), 0o600); err != nil {
			return fmt.Errorf("write admin password: %w", err)
		}
	}

	if _, err := os.Stat(adminPasswordHashFile); errors.Is(err, os.ErrNotExist) {
		rawPwd, readErr := os.ReadFile(adminPasswordFile)
		if readErr != nil {
			return fmt.Errorf("read admin password: %w", readErr)
		}
		hash, hashErr := bcrypt.GenerateFromPassword([]byte(strings.TrimRight(string(rawPwd), "\r\n")), bcrypt.DefaultCost)
		if hashErr != nil {
			return fmt.Errorf("hash admin password: %w", hashErr)
		}
		if err := composeWriteFileAtomic(adminPasswordHashFile, hash, 0o600); err != nil {
			return fmt.Errorf("write admin password hash: %w", err)
		}
	}

	for _, pair := range legacyPairs {
		removeFileIfExists(pair[0])
	}

	if info, err := os.Stat(edgeKeyFile); err != nil || info.Size() == 0 {
		key, genErr := randomBase64Bytes(32)
		if genErr != nil {
			return fmt.Errorf("generate edge onboarding key: %w", genErr)
		}
		if err := composeWriteFileAtomic(edgeKeyFile, []byte(key), 0o600); err != nil {
			return fmt.Errorf("write edge onboarding key: %w", err)
		}
	}

	rawCore, err := os.ReadFile(coreConfigPath)
	if err != nil {
		return fmt.Errorf("read core.json: %w", err)
	}
	doc := map[string]any{}
	if err := json.Unmarshal(rawCore, &doc); err != nil {
		return fmt.Errorf("parse core.json: %w", err)
	}

	authMap := ensureMapField(doc, "auth")
	if rawJWT, err := os.ReadFile(jwtSecretFile); err == nil {
		authMap["jwt_secret"] = strings.TrimRight(string(rawJWT), "\r\n")
	}
	if rawHash, err := os.ReadFile(adminPasswordHashFile); err == nil {
		localUsers := ensureMapField(authMap, "local_users")
		localUsers["admin"] = strings.TrimRight(string(rawHash), "\r\n")
	}

	delete(doc, "srql")

	coreSecMode := envOrDefault(lookup, "CORE_SECURITY_MODE", "mtls")
	coreServerName := envOrDefault(lookup, "CORE_SERVER_NAME", "core.serviceradar")
	if coreSecMode == "mtls" {
		sec := ensureMapField(doc, "security")
		sec["mode"] = "mtls"
		sec["cert_dir"] = opts.CertDir
		sec["server_name"] = coreServerName
		sec["role"] = "core"
		delete(sec, "trust_domain")
		delete(sec, "workload_socket")
	}

	cnpgMap := ensureMapField(doc, "cnpg")
	cnpgMap["host"] = cnpgHost
	cnpgMap["port"] = cnpgPort
	cnpgMap["database"] = cnpgDB
	cnpgMap["username"] = cnpgUser
	cnpgMap["password"] = cnpgPassword
	cnpgMap["ssl_mode"] = cnpgSSLMode
	if cnpgSSLMode != "disable" {
		cnpgMap["tls"] = map[string]any{
			"ca_file":   filepath.Join(opts.CertDir, "root.pem"),
			"cert_file": filepath.Join(opts.CertDir, "core.pem"),
			"key_file":  filepath.Join(opts.CertDir, "core-key.pem"),
		}
	}

	doc["database"] = map[string]any{
		"addresses":  []string{fmt.Sprintf("%s:%d", cnpgHost, cnpgPort)},
		"name":       cnpgDB,
		"username":   cnpgUser,
		"password":   cnpgPassword,
		"max_conns":  10,
		"idle_conns": 5,
		"tls": map[string]any{
			"ca_file":     filepath.Join(opts.CertDir, "root.pem"),
			"cert_file":   filepath.Join(opts.CertDir, "core.pem"),
			"key_file":    filepath.Join(opts.CertDir, "core-key.pem"),
			"server_name": cnpgHost + ".serviceradar",
		},
		"settings": map[string]any{
			"max_execution_time":                       60,
			"output_format_json_quote_64bit_int":       0,
			"allow_experimental_live_view":             1,
			"idle_connection_timeout":                  600,
			"join_use_nulls":                           1,
			"input_format_defaults_for_omitted_fields": 1,
		},
	}

	natsMap := ensureMapField(doc, "nats")
	if _, exists := natsMap["url"]; !exists {
		natsMap["url"] = "nats://nats:4222"
	}
	if _, exists := natsMap["domain"]; !exists {
		natsMap["domain"] = ""
	}
	if _, exists := natsMap["security"]; !exists {
		natsMap["security"] = map[string]any{
			"mode":        "mtls",
			"cert_dir":    opts.CertDir,
			"role":        "core",
			"server_name": "nats.serviceradar",
			"tls": map[string]any{
				"cert_file":      filepath.Join(opts.CertDir, "core.pem"),
				"key_file":       filepath.Join(opts.CertDir, "core-key.pem"),
				"ca_file":        filepath.Join(opts.CertDir, "root.pem"),
				"client_ca_file": filepath.Join(opts.CertDir, "root.pem"),
			},
		}
	}

	rawEdgeKey, err := os.ReadFile(edgeKeyFile)
	if err != nil {
		return fmt.Errorf("read edge onboarding key: %w", err)
	}
	edgeMap := ensureMapField(doc, "edge_onboarding")
	edgeMap["enabled"] = true
	edgeMap["encryption_key"] = strings.TrimRight(string(rawEdgeKey), "\r\n")
	if _, exists := edgeMap["default_selectors"]; !exists {
		edgeMap["default_selectors"] = []string{"unix:uid:0", "unix:gid:0", "unix:user:root", "unix:group:root"}
	}
	defaultMeta := ensureMapField(edgeMap, "default_metadata")
	if edgeEndpoint != "" && edgeSecMode == "mtls" {
		defaultMeta["checker"] = map[string]any{
			"security_mode":    "mtls",
			"checker_endpoint": edgeEndpoint,
			"gateway_endpoint": edgeEndpoint,
			"core_address":     "core:50052",
			"kv_address":       "datasvc:50057",
		}
	} else if _, exists := defaultMeta["checker"]; !exists {
		defaultMeta["checker"] = map[string]any{}
	}
	if _, exists := edgeMap["join_token_ttl"]; !exists {
		edgeMap["join_token_ttl"] = "15m"
	}
	if _, exists := edgeMap["download_token_ttl"]; !exists {
		edgeMap["download_token_ttl"] = "10m"
	}

	encoded, err := json.MarshalIndent(doc, "", "  ")
	if err != nil {
		return fmt.Errorf("encode core.json: %w", err)
	}
	encoded = append(encoded, '\n')
	if err := composeWriteFileAtomic(coreConfigPath, encoded, 0o644); err != nil {
		return fmt.Errorf("write core.json: %w", err)
	}

	fmt.Println("Configuration update complete!")
	return nil
}
