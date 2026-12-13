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
	securityModeMTLS           = "mtls"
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

type composeUpdateOptions struct {
	CertDir      string
	AuthDir      string
	AdminDir     string
	ConfigDir    string
	TemplatePath string
	LookupEnv    func(string) (string, bool)
}

// RunComposeUpdateConfig replaces docker/compose/update-config.sh with a native distroless Go command.
func RunComposeUpdateConfig() error {
	return runComposeUpdateConfig(composeUpdateOptions{
		CertDir:      defaultComposeCertDir,
		AuthDir:      defaultComposeAuthDir,
		AdminDir:     defaultComposeAdminDir,
		ConfigDir:    defaultComposeConfigDir,
		TemplatePath: defaultComposeTemplatePath,
		LookupEnv:    os.LookupEnv,
	})
}

func envOrDefault(lookup func(string) (string, bool), key, fallback string) string {
	if val, ok := lookup(key); ok && val != "" {
		return val
	}
	return fallback
}

func isTruthyEnv(val string) bool {
	switch val {
	case "1", "true", "TRUE", "yes", "YES", "y", "Y", "on", "ON":
		return true
	default:
		return false
	}
}

// regularFileSize reports the size of the regular file at path, or exists=false
// when nothing is there. Any other file type is an error.
func regularFileSize(path string) (size int64, exists bool, err error) {
	info, err := os.Stat(path)
	if errors.Is(err, os.ErrNotExist) {
		return 0, false, nil
	}
	if err != nil {
		return 0, false, err
	}
	if !info.Mode().IsRegular() {
		return 0, false, fmt.Errorf("%w: %s", errNotRegularFile, path)
	}
	return info.Size(), true, nil
}

func fileMissing(path string) (bool, error) {
	_, exists, err := regularFileSize(path)
	return !exists, err
}

func jqAbsent(m map[string]any, key string) bool {
	v, ok := m[key]
	return !ok || v == nil || v == false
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

func moveLegacySecret(src, dest string, rename func(oldPath, newPath string) error) error {
	// An empty destination holds no secret, so it must not suppress migration.
	if destSize, _, err := regularFileSize(dest); err != nil || destSize > 0 {
		return err
	}
	if srcMissing, err := fileMissing(src); err != nil || srcMissing {
		return err
	}
	if err := os.MkdirAll(filepath.Dir(dest), 0o700); err != nil {
		return err
	}
	if err := rename(src, dest); err == nil {
		return nil
	}
	// Cross-device fallback (e.g., separate Docker volumes): write to a
	// temporary file on the destination volume and atomically rename before
	// deleting the source so an interrupted copy can never leave a partial
	// destination that suppresses retry and causes the source to be removed.
	data, err := os.ReadFile(src)
	if err != nil {
		return err
	}
	if err := composeWriteFileAtomic(dest, data, 0o600); err != nil {
		return err
	}
	return os.Remove(src)
}

func readCredential(path string) (string, error) {
	raw, err := os.ReadFile(path)
	if err != nil {
		return "", err
	}
	if strings.TrimSpace(string(raw)) == "" {
		return "", fmt.Errorf("%w: %s", errEmptyCredential, path)
	}
	return strings.TrimRight(string(raw), "\r\n"), nil
}

func removeFileIfExists(path string) error {
	if err := os.Remove(path); err != nil && !errors.Is(err, os.ErrNotExist) {
		return err
	}
	return nil
}

func composeWriteFileAtomic(dest string, data []byte, mode os.FileMode) error {
	if info, err := os.Stat(dest); err == nil {
		mode = info.Mode().Perm()
	} else if !errors.Is(err, os.ErrNotExist) {
		return err
	}
	tmp := dest + ".tmp"
	if err := removeFileIfExists(tmp); err != nil {
		return err
	}
	f, err := os.OpenFile(tmp, os.O_WRONLY|os.O_CREATE|os.O_EXCL, mode)
	if err != nil {
		return err
	}
	if _, err := f.Write(data); err != nil {
		_ = f.Close()
		_ = os.Remove(tmp)
		return err
	}
	if err := f.Sync(); err != nil {
		_ = f.Close()
		_ = os.Remove(tmp)
		return err
	}
	if err := f.Close(); err != nil {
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

func runComposeUpdateConfig(opts composeUpdateOptions) error {
	lookup := opts.LookupEnv

	coreConfigPath := filepath.Join(opts.ConfigDir, "core.json")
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
		raw, readErr := os.ReadFile(pwdFile)
		switch {
		case readErr == nil:
			cnpgPassword = strings.NewReplacer("\r", "", "\n", "").Replace(string(raw))
		case !errors.Is(readErr, os.ErrNotExist):
			return fmt.Errorf("read CNPG_PASSWORD_FILE %s: %w", pwdFile, readErr)
		}
	}

	doc, err := loadComposeCoreConfig(opts, coreConfigPath, forceRegen)
	if err != nil {
		return err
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
		if err := moveLegacySecret(pair[0], pair[1], os.Rename); err != nil {
			return fmt.Errorf("migrate legacy secret %s: %w", pair[0], err)
		}
	}

	jwtSecret, err := ensureHexCredential(jwtSecretFile, "jwt secret")
	if err != nil {
		return err
	}
	if _, err := ensureHexCredential(apiKeyFile, "api key"); err != nil {
		return err
	}
	adminPasswordHash, err := ensureAdminPasswordHash(adminPasswordFile, adminPasswordHashFile)
	if err != nil {
		return err
	}
	edgeKey, err := ensureEdgeKey(edgeKeyFile)
	if err != nil {
		return err
	}

	for _, pair := range legacyPairs {
		if err := removeFileIfExists(pair[0]); err != nil {
			return fmt.Errorf("remove legacy secret %s: %w", pair[0], err)
		}
	}

	authMap := ensureMapField(doc, "auth")
	authMap["jwt_secret"] = jwtSecret
	localUsers := ensureMapField(authMap, "local_users")
	localUsers["admin"] = adminPasswordHash

	delete(doc, "srql")

	coreSecMode := envOrDefault(lookup, "CORE_SECURITY_MODE", securityModeMTLS)
	coreServerName := envOrDefault(lookup, "CORE_SERVER_NAME", "core.serviceradar")
	if coreSecMode == securityModeMTLS {
		sec := ensureMapField(doc, "security")
		sec["mode"] = securityModeMTLS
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
	if jqAbsent(natsMap, "url") {
		natsMap["url"] = "nats://nats:4222"
	}
	if jqAbsent(natsMap, "domain") {
		natsMap["domain"] = ""
	}
	if jqAbsent(natsMap, "security") {
		natsMap["security"] = map[string]any{
			"mode":        securityModeMTLS,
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

	edgeMap := ensureMapField(doc, "edge_onboarding")
	edgeMap["enabled"] = true
	edgeMap["encryption_key"] = edgeKey
	if jqAbsent(edgeMap, "default_selectors") {
		edgeMap["default_selectors"] = []string{"unix:uid:0", "unix:gid:0", "unix:user:root", "unix:group:root"}
	}
	defaultMeta := ensureMapField(edgeMap, "default_metadata")
	if edgeEndpoint != "" && edgeSecMode == securityModeMTLS {
		defaultMeta["checker"] = map[string]any{
			"security_mode":    securityModeMTLS,
			"checker_endpoint": edgeEndpoint,
			"gateway_endpoint": edgeEndpoint,
			"core_address":     "core:50052",
			"kv_address":       "datasvc:50057",
		}
	} else if jqAbsent(defaultMeta, "checker") {
		defaultMeta["checker"] = map[string]any{}
	}
	if jqAbsent(edgeMap, "join_token_ttl") {
		edgeMap["join_token_ttl"] = "15m"
	}
	if jqAbsent(edgeMap, "download_token_ttl") {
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

func loadComposeCoreConfig(opts composeUpdateOptions, coreConfigPath string, forceRegen bool) (map[string]any, error) {
	for _, dir := range []string{opts.ConfigDir, filepath.Join(opts.ConfigDir, "checkers")} {
		if err := os.MkdirAll(dir, 0o755); err != nil {
			return nil, fmt.Errorf("create dir %s: %w", dir, err)
		}
	}
	for _, dir := range []string{opts.AuthDir, opts.AdminDir} {
		if err := os.MkdirAll(dir, 0o700); err != nil {
			return nil, fmt.Errorf("create dir %s: %w", dir, err)
		}
		if err := os.Chmod(dir, 0o700); err != nil {
			return nil, fmt.Errorf("chmod dir %s: %w", dir, err)
		}
	}

	coreMissing, err := fileMissing(coreConfigPath)
	if err != nil {
		return nil, fmt.Errorf("stat core.json: %w", err)
	}
	sourcePath := coreConfigPath
	if coreMissing || forceRegen {
		sourcePath = opts.TemplatePath
	}
	rawCore, err := os.ReadFile(sourcePath)
	if err != nil {
		return nil, fmt.Errorf("read core config %s: %w", sourcePath, err)
	}
	doc := map[string]any{}
	if err := json.Unmarshal(rawCore, &doc); err != nil {
		return nil, fmt.Errorf("parse core config %s: %w", sourcePath, err)
	}
	if doc == nil {
		return nil, fmt.Errorf("parse core config %s: %w", sourcePath, errNullCoreConfig)
	}

	return doc, nil
}

func ensureHexCredential(path, name string) (string, error) {
	if missing, err := fileMissing(path); err != nil {
		return "", fmt.Errorf("stat %s: %w", name, err)
	} else if missing {
		secret, err := randomHexBytes(32)
		if err != nil {
			return "", fmt.Errorf("generate %s: %w", name, err)
		}
		if err := composeWriteFileAtomic(path, []byte(secret), 0o600); err != nil {
			return "", fmt.Errorf("write %s: %w", name, err)
		}
	}
	secret, err := readCredential(path)
	if err != nil {
		return "", fmt.Errorf("read %s: %w", name, err)
	}
	return secret, nil
}

func ensureAdminPasswordHash(adminPasswordFile, adminPasswordHashFile string) (string, error) {
	if missing, err := fileMissing(adminPasswordFile); err != nil {
		return "", fmt.Errorf("stat admin password: %w", err)
	} else if missing {
		hashMissing, hashErr := fileMissing(adminPasswordHashFile)
		if hashErr != nil {
			return "", fmt.Errorf("stat admin password hash: %w", hashErr)
		}
		if !hashMissing {
			return "", fmt.Errorf("%w: %s", errOrphanedAdminHash, adminPasswordHashFile)
		}
		pwd, genErr := randomBase64Bytes(12)
		if genErr != nil {
			return "", fmt.Errorf("generate admin password: %w", genErr)
		}
		if err := composeWriteFileAtomic(adminPasswordFile, []byte(pwd), 0o600); err != nil {
			return "", fmt.Errorf("write admin password: %w", err)
		}
	}
	adminPassword, err := readCredential(adminPasswordFile)
	if err != nil {
		return "", fmt.Errorf("read admin password: %w", err)
	}

	if missing, err := fileMissing(adminPasswordHashFile); err != nil {
		return "", fmt.Errorf("stat admin password hash: %w", err)
	} else if missing {
		hash, hashErr := generateBcryptNonInteractive(strings.TrimSpace(adminPassword), defaultCost)
		if hashErr != nil {
			return "", fmt.Errorf("hash admin password: %w", hashErr)
		}
		if err := composeWriteFileAtomic(adminPasswordHashFile, []byte(hash), 0o600); err != nil {
			return "", fmt.Errorf("write admin password hash: %w", err)
		}
	}
	adminPasswordHash, err := readCredential(adminPasswordHashFile)
	if err != nil {
		return "", fmt.Errorf("read admin password hash: %w", err)
	}
	if err := bcrypt.CompareHashAndPassword([]byte(adminPasswordHash), []byte(strings.TrimSpace(adminPassword))); err != nil {
		return "", fmt.Errorf("verify admin password against %s: %w", adminPasswordHashFile, err)
	}

	return adminPasswordHash, nil
}

func ensureEdgeKey(edgeKeyFile string) (string, error) {
	edgeKeySize, _, err := regularFileSize(edgeKeyFile)
	if err != nil {
		return "", fmt.Errorf("stat edge onboarding key: %w", err)
	}
	if edgeKeySize == 0 {
		key, genErr := randomBase64Bytes(32)
		if genErr != nil {
			return "", fmt.Errorf("generate edge onboarding key: %w", genErr)
		}
		if err := composeWriteFileAtomic(edgeKeyFile, []byte(key), 0o600); err != nil {
			return "", fmt.Errorf("write edge onboarding key: %w", err)
		}
	}
	edgeKey, err := readCredential(edgeKeyFile)
	if err != nil {
		return "", fmt.Errorf("read edge onboarding key: %w", err)
	}

	return edgeKey, nil
}
