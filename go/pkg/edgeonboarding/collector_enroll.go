package edgeonboarding

import (
	"bytes"
	"context"
	"crypto/ed25519"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"time"
)

const (
	collectorTokenV2Prefix = "collectorpkg-v2:"

	collectorSyslogConfig         = "flowgger.toml"
	collectorOTELConfig           = "otel.toml"
	defaultCollectorNATSCredsName = "nats-collector.creds"
	collectorConfigDir            = "/etc/serviceradar"
	collectorCertsDir             = collectorConfigDir + "/certs"
	collectorCredsDir             = collectorConfigDir + "/creds"
	collectorCredsPath            = collectorCredsDir + "/" + defaultCollectorNATSCredsName
)

var (
	ErrCollectorTokenInvalid         = errors.New("collector token is invalid")
	ErrCollectorTokenExpired         = errors.New("collector token is expired")
	ErrCollectorBundleDownloadFailed = errors.New("collector bundle download failed")
	ErrCollectorBundleIncomplete     = errors.New("collector bundle is incomplete")
	ErrCollectorConfigExists         = errors.New("collector config already exists")
	ErrCollectorCertsExist           = errors.New("collector certs already exist")
	ErrCollectorCredsExist           = errors.New("collector creds already exist")
)

type collectorTokenPayload struct {
	BaseURL    string `json:"u"`
	PackageID  string `json:"p"`
	Secret     string `json:"t"`
	ExpiresAt  *int64 `json:"e,omitempty"`
	ConfigFile string `json:"f,omitempty"`
}

// CollectorEnrollOptions controls collector enrollment.
type CollectorEnrollOptions struct {
	Token         string
	BaseURL       string
	ConfigDir     string
	ConfigFile    string
	CertsDir      string
	CredsDir      string
	HTTPClient    *http.Client
	Logf          func(string, ...interface{})
	SkipOverwrite bool
}

// EnrollCollectorFromToken downloads a collector bundle and installs config/creds/certs.
func EnrollCollectorFromToken(ctx context.Context, opts CollectorEnrollOptions) error {
	payload, err := parseCollectorToken(opts.Token, opts.BaseURL)
	if err != nil {
		return err
	}

	target, err := prepareCollectorInstall(payload.ConfigFile, opts)
	if err != nil {
		return err
	}
	bundleURL := fmt.Sprintf("%s/api/collectors/%s/bundle", strings.TrimRight(payload.BaseURL, "/"), payload.PackageID)
	files, err := downloadCollectorBundle(ctx, opts, bundleURL, target)
	if err != nil {
		return err
	}
	return target.install(files)
}

// InstallCollectorBundle installs an already redeemed native bundle. It never
// contacts Core or spends a second token. The caller selects the primary input.
func InstallCollectorBundle(dir string, opts CollectorEnrollOptions) error {
	if strings.TrimSpace(opts.Token) != "" || strings.TrimSpace(dir) == "" {
		return fmt.Errorf("%w: choose either a collector directory or a token", ErrCollectorBundleIncomplete)
	}
	target, err := prepareCollectorInstall(opts.ConfigFile, opts)
	if err != nil {
		return err
	}
	files, err := readBundleDirectory(dir, target.bundlePaths())
	if err != nil {
		return err
	}
	return target.install(files)
}

type collectorInstall struct {
	configDir, certsDir, credsPath string
	configs                        []string
	configPaths                    map[string][]byte
	hostCerts                      string
	certsWriteErr                  error
	owner                          fileOwner
	skipOverwrite                  bool
	logf                           func(string, ...any)
}

func prepareCollectorInstall(primary string, opts CollectorEnrollOptions) (*collectorInstall, error) {
	names, err := expectedCollectorConfigs(primary, opts.ConfigFile)
	if err != nil {
		return nil, err
	}
	configDir, err := filepath.Abs(defaultIfEmpty(opts.ConfigDir, collectorConfigDir))
	if err != nil {
		return nil, fmt.Errorf("resolve collector config directory: %w", err)
	}
	certsDir, err := filepath.Abs(defaultIfEmpty(opts.CertsDir, collectorCertsDir))
	if err != nil {
		return nil, fmt.Errorf("resolve collector certificates directory: %w", err)
	}
	credsDir, err := filepath.Abs(defaultIfEmpty(opts.CredsDir, collectorCredsDir))
	if err != nil {
		return nil, fmt.Errorf("resolve collector credentials directory: %w", err)
	}
	dest := &collectorInstall{
		configDir: configDir,
		certsDir:  certsDir,
		credsPath: filepath.Join(credsDir, defaultCollectorNATSCredsName),
		configs:   names, skipOverwrite: opts.SkipOverwrite, logf: opts.Logf,
	}
	if err := dest.prepareConfigPaths(); err != nil {
		return nil, err
	}
	dest.owner, err = collectorOwner(dest.certsDir, credsDir, dest.configDir)
	if err != nil {
		return nil, err
	}
	dest.hostCerts, err = dest.hostCertState()
	if err != nil {
		return nil, fmt.Errorf("%w: %w", errCollectorDestinationInvalid, err)
	}
	// Refuse local conflicts before sending a single-use token to Core.
	if err := dest.checkDestinations(true); err != nil {
		return nil, err
	}
	return dest, nil
}

// Service managers need absolute paths even when srctl received relative
// directories. The generator uses JSON string literals in JSON and TOML.
func (dest *collectorInstall) prepareConfigPaths() error {
	paths := map[string]string{
		collectorCredsPath: dest.credsPath,
		collectorCertsDir:  dest.certsDir,
	}
	for _, name := range collectorCertNames() {
		paths[collectorCertsDir+"/"+name] = filepath.Join(dest.certsDir, name)
	}
	for _, name := range []string{collectorSyslogConfig, collectorOTELConfig} {
		paths[collectorConfigDir+"/"+name] = filepath.Join(dest.configDir, name)
	}
	dest.configPaths = make(map[string][]byte)
	for source, target := range paths {
		if source == target {
			continue
		}
		literal, err := json.Marshal(target)
		if err != nil {
			return fmt.Errorf("encode collector path: %w", err)
		}
		dest.configPaths[source] = literal
	}
	return nil
}

// Only rewrite generated path settings. A partition or another operator
// value can contain exactly the same text as a default path.
const collectorPathKey = `(?:config_file|cert_dir|cert_file|key_file|ca_file|` +
	`nats_tls_ca_file|nats_tls_cert|nats_tls_key|nats_creds_file|creds_file)`

var collectorPathSetting = regexp.MustCompile(
	`(?m)(?:^[ \t]*` + collectorPathKey + `[ \t]*=[ \t]*|` +
		`"` + collectorPathKey + `"\s*:\s*)"` + collectorConfigDir + `/[^"\\\r\n]*"`,
)

func (dest *collectorInstall) rewriteConfig(data []byte) []byte {
	if len(dest.configPaths) == 0 {
		return data
	}
	return collectorPathSetting.ReplaceAllFunc(data, func(setting []byte) []byte {
		start := bytes.Index(setting, []byte(`"/`))
		source := setting[start+1 : len(setting)-1]
		if literal, ok := dest.configPaths[string(source)]; ok {
			return append(setting[:start:start], literal...)
		}
		return setting
	})
}

func (dest *collectorInstall) bundlePaths() []string {
	certs := collectorCertNames()
	paths := make([]string, 0, 1+len(certs)+len(dest.configs))
	paths = append(paths, "creds/nats.creds")
	for _, name := range certs {
		paths = append(paths, "certs/"+name)
	}
	for _, name := range dest.configs {
		paths = append(paths, "config/"+name)
	}
	return paths
}

func (dest *collectorInstall) validate(files bundleFiles) (bool, error) {
	if len(files["creds/nats.creds"]) == 0 {
		return false, ErrCollectorBundleIncomplete
	}
	primaryPath := filepath.Join(dest.configDir, dest.configs[0])
	for _, name := range dest.configs {
		data := files["config/"+name]
		if len(data) == 0 {
			return false, fmt.Errorf("%w: missing or empty %s", ErrCollectorBundleIncomplete, name)
		}
		// Check the settings the collector will actually read, after any
		// directory overrides, before publishing credentials or keys.
		data = dest.rewriteConfig(data)
		if err := validateCollectorConfig(primaryPath, name, data, dest.credsPath); err != nil {
			return false, err
		}
		files["config/"+name] = data
	}
	if err := dest.checkDestinations(false); err != nil {
		return false, err
	}
	bundled, err := dest.validateCertificates(files)
	if err != nil {
		return false, err
	}
	if bundled && dest.certsWriteErr != nil {
		return false, dest.certsWriteErr
	}
	return bundled, nil
}

func (dest *collectorInstall) install(files bundleFiles) error {
	bundled, err := dest.validate(files)
	if err != nil {
		return err
	}
	if bundled {
		for _, name := range collectorCertNames() {
			mode := os.FileMode(0o644)
			if name == "collector-key.pem" {
				mode = 0o600
			}
			if err := dest.owner.writeFile(filepath.Join(dest.certsDir, name), files["certs/"+name], mode); err != nil {
				return err
			}
		}
	}
	if err := dest.owner.writeFile(dest.credsPath, files["creds/nats.creds"], 0o600); err != nil {
		return err
	}
	for _, name := range dest.configs {
		data := files["config/"+name]
		if err := dest.owner.writeFile(filepath.Join(dest.configDir, name), data, 0o644); err != nil {
			return fmt.Errorf("write collector config: %w", err)
		}
	}
	if dest.logf != nil {
		dest.logf("Collector enrollment complete. Wrote %s in %s, certs in %s, creds to %s", strings.Join(dest.configs, ", "), dest.configDir, dest.certsDir, dest.credsPath)
	}
	return nil
}

func parseCollectorToken(raw, overrideBaseURL string) (*collectorTokenPayload, error) {
	trimmed := strings.TrimSpace(raw)
	if trimmed == "" {
		return nil, ErrCollectorTokenInvalid
	}

	if strings.HasPrefix(trimmed, collectorTokenV2Prefix) {
		return parseSignedCollectorToken(trimmed, overrideBaseURL)
	}

	return nil, ErrCollectorTokenInvalid
}

func parseSignedCollectorToken(raw, overrideBaseURL string) (*collectorTokenPayload, error) {
	encoded := strings.TrimPrefix(strings.TrimSpace(raw), collectorTokenV2Prefix)
	encodedPayload, encodedSignature, ok := strings.Cut(encoded, onboardingTokenSignatureSep)
	if !ok || encodedPayload == "" || encodedSignature == "" {
		return nil, ErrCollectorTokenInvalid
	}

	data, err := base64.RawURLEncoding.DecodeString(encodedPayload)
	if err != nil {
		return nil, ErrCollectorTokenInvalid
	}

	signature, err := base64.RawURLEncoding.DecodeString(encodedSignature)
	if err != nil {
		return nil, ErrCollectorTokenInvalid
	}

	publicKey, err := onboardingTokenPublicKey()
	if err != nil {
		return nil, err
	}

	if !ed25519.Verify(publicKey, data, signature) {
		return nil, ErrOnboardingTokenInvalidSignature
	}

	var payload collectorTokenPayload
	if err := json.Unmarshal(data, &payload); err != nil {
		return nil, ErrCollectorTokenInvalid
	}

	payload.BaseURL = strings.TrimSpace(payload.BaseURL)
	payload.PackageID = strings.TrimSpace(payload.PackageID)
	payload.Secret = strings.TrimSpace(payload.Secret)
	payload.ConfigFile = strings.TrimSpace(payload.ConfigFile)

	if payload.PackageID == "" || payload.Secret == "" {
		return nil, ErrCollectorTokenInvalid
	}

	if baseURL := strings.TrimSpace(overrideBaseURL); baseURL != "" {
		payload.BaseURL = baseURL
	}

	normalizedBaseURL, err := normalizeBaseURL(payload.BaseURL)
	if err != nil {
		return nil, err
	}
	payload.BaseURL = normalizedBaseURL

	if payload.ExpiresAt != nil && time.Now().Unix() > *payload.ExpiresAt {
		return nil, ErrCollectorTokenExpired
	}

	return &payload, nil
}

func defaultIfEmpty(value, fallback string) string {
	if strings.TrimSpace(value) == "" {
		return fallback
	}
	return strings.TrimSpace(value)
}

func downloadCollectorBundle(ctx context.Context, opts CollectorEnrollOptions, bundleURL string, dest *collectorInstall) (bundleFiles, error) {
	req, err := newBundleDownloadRequest(ctx, bundleURL, strings.TrimSpace(opts.Token))
	if err != nil {
		return nil, err
	}
	req.Header.Set(hostCertsHeader, dest.hostCerts)
	if opts.SkipOverwrite || dest.certsWriteErr != nil {
		req.Header.Set(skipOverwriteHeader, "true")
	} else {
		req.Header.Set(skipOverwriteHeader, "false")
	}

	client := opts.HTTPClient
	if client == nil {
		client = http.DefaultClient
	}

	resp, err := client.Do(req)
	if err != nil {
		return nil, fmt.Errorf("download bundle: %w", err)
	}
	defer func() { _ = resp.Body.Close() }()

	if preflightErr := collectorPreflightError(resp, dest); preflightErr != nil {
		return nil, preflightErr
	}
	if resp.StatusCode != http.StatusOK {
		body, _ := io.ReadAll(io.LimitReader(resp.Body, 2048))
		return nil, fmt.Errorf("%w (%s): %s", ErrCollectorBundleDownloadFailed, resp.Status, strings.TrimSpace(string(body)))
	}

	files, err := readBundleArchive(resp.Body, dest.bundlePaths())
	if err != nil {
		return nil, fmt.Errorf("%w: %w", ErrCollectorBundleIncomplete, err)
	}
	return files, nil
}
