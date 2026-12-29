package edgeonboarding

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"strings"
)

const (
	hostCertsHeader            = "X-ServiceRadar-Host-Certs"
	skipOverwriteHeader        = "X-ServiceRadar-Skip-Overwrite"
	preflightErrorHeader       = "X-ServiceRadar-Preflight-Error"
	hostCertsAbsent            = "absent"
	hostCertsPartial           = "partial"
	hostCertsComplete          = "complete"
	preflightHostCertsRequired = "host_certs_required"
	preflightCertsExist        = "certs_exist"
	collectorCredsFileKey      = "creds_file"
)

var (
	errCollectorServiceUser        = errors.New("install the collector package to create the serviceradar service user before enrollment")
	errCollectorDestinationInvalid = errors.New("invalid collector destination")
	tomlInlineCredsKey             = regexp.MustCompile(`(?:\{|,)[ \t]*(?:[A-Za-z0-9_.-]+\.)?["']?(?:nats_creds_file|creds_file)["']?[ \t]*=`)
)

func collectorCertNames() []string {
	return []string{"collector.pem", "collector-key.pem", "ca-chain.pem"}
}

// Check the primary input for both install paths before spending a token.
// A signed Helm bundle also has a filename, but no native configuration.
func expectedCollectorConfigs(primary, override string) ([]string, error) {
	names := []string{primary}
	switch primary {
	case collectorSyslogConfig, collectorOTELConfig:
		names = append(names, "log-collector.toml")
	case "flow-collector.json", "trapd.json":
	default:
		return nil, fmt.Errorf("%w: expected a native collector input", ErrCollectorBundleIncomplete)
	}
	if name := strings.TrimSpace(override); name != "" && !slices.Contains(names, name) {
		return nil, fmt.Errorf("%w: --config-file must name the signed input or its launcher", ErrCollectorBundleIncomplete)
	}
	return names, nil
}

func checkCollectorDestinations(configDir, certsDir, credsPath string, names []string, skipOverwrite bool) error {
	for _, dir := range []string{configDir, certsDir, filepath.Dir(credsPath)} {
		if err := checkCollectorDir(dir); err != nil {
			return err
		}
	}
	for _, name := range names {
		if !filepath.IsLocal(name) || filepath.Base(name) != name {
			return ErrCollectorBundleIncomplete
		}
		if err := checkCollectorTarget(filepath.Join(configDir, name), ErrCollectorConfigExists, skipOverwrite); err != nil {
			return err
		}
	}
	if err := checkCollectorTarget(credsPath, ErrCollectorCredsExist, skipOverwrite); err != nil {
		return err
	}
	for _, name := range collectorCertNames() {
		if err := checkCollectorTarget(filepath.Join(certsDir, name), nil, false); err != nil {
			return err
		}
	}
	return nil
}

func checkCollectorDir(dir string) error {
	for cur := filepath.Clean(dir); ; cur = filepath.Dir(cur) {
		info, err := os.Stat(cur)
		if err == nil {
			if !info.IsDir() {
				return fmt.Errorf("%w: %s is not a directory", errCollectorDestinationInvalid, cur)
			}
			return nil
		}
		if !errors.Is(err, os.ErrNotExist) {
			return fmt.Errorf("%w: check directory %s: %w", errCollectorDestinationInvalid, dir, err)
		}
		if _, lerr := os.Lstat(cur); lerr == nil {
			return fmt.Errorf("%w: %s is not a directory", errCollectorDestinationInvalid, cur)
		}
		parent := filepath.Dir(cur)
		if parent == cur {
			return fmt.Errorf("%w: check directory %s: %w", errCollectorDestinationInvalid, dir, err)
		}
	}
}

func checkCollectorTarget(target string, conflict error, skipOverwrite bool) error {
	info, err := os.Lstat(target)
	switch {
	case errors.Is(err, os.ErrNotExist):
		return nil
	case err != nil:
		return fmt.Errorf("%w: check destination %s: %w", errCollectorDestinationInvalid, target, err)
	case info.IsDir():
		return fmt.Errorf("%w: %s is a directory", errCollectorDestinationInvalid, target)
	case skipOverwrite && conflict != nil:
		return fmt.Errorf("%w: %s. Review and back up installed files before using --force to replace them", conflict, target)
	default:
		return nil
	}
}

func validateCollectorConfig(name string, data []byte) error {
	if filepath.Ext(name) == ".json" {
		return validateJSONCollectorCreds(name, data)
	}
	return validateTOMLCollectorCreds(name, data)
}

func validateJSONCollectorCreds(name string, data []byte) error {
	dec := json.NewDecoder(bytes.NewReader(data))
	if err := validateJSONCredsValue(name, data, dec); err != nil {
		return err
	}
	if _, err := dec.Token(); !errors.Is(err, io.EOF) {
		return fmt.Errorf("%w: invalid JSON in %s", ErrCollectorBundleIncomplete, name)
	}
	return nil
}

func validateJSONCredsValue(name string, data []byte, dec *json.Decoder) error {
	tok, err := dec.Token()
	if err != nil {
		return fmt.Errorf("%w: invalid JSON in %s: %w", ErrCollectorBundleIncomplete, name, err)
	}
	delim, ok := tok.(json.Delim)
	if !ok {
		return nil
	}
	switch delim {
	case '{':
		for dec.More() {
			keyStart := dec.InputOffset()
			keyTok, err := dec.Token()
			if err != nil {
				return fmt.Errorf("%w: invalid JSON in %s: %w", ErrCollectorBundleIncomplete, name, err)
			}
			keyEnd := dec.InputOffset()
			key, _ := keyTok.(string)
			if key == agentConfigKeyNATSCredsFile || key == collectorCredsFileKey {
				rawKey := bytes.TrimSpace(bytes.TrimLeft(data[keyStart:keyEnd], " \t\r\n,{"))
				valStart := dec.InputOffset()
				valTok, err := dec.Token()
				if err != nil {
					return fmt.Errorf("%w: invalid JSON in %s: %w", ErrCollectorBundleIncomplete, name, err)
				}
				valEnd := dec.InputOffset()
				val, ok := valTok.(string)
				rawVal := bytes.TrimSpace(bytes.TrimLeft(data[valStart:valEnd], " \t\r\n:"))
				if !ok || val != collectorCredsPath || string(rawKey) != `"`+key+`"` || string(rawVal) != `"`+collectorCredsPath+`"` {
					return fmt.Errorf("%w: unsupported NATS credentials path in %s", ErrCollectorBundleIncomplete, name)
				}
				continue
			}
			if err := validateJSONCredsValue(name, data, dec); err != nil {
				return err
			}
		}
		if _, err := dec.Token(); err != nil {
			return fmt.Errorf("%w: invalid JSON in %s: %w", ErrCollectorBundleIncomplete, name, err)
		}
	case '[':
		for dec.More() {
			if err := validateJSONCredsValue(name, data, dec); err != nil {
				return err
			}
		}
		if _, err := dec.Token(); err != nil {
			return fmt.Errorf("%w: invalid JSON in %s: %w", ErrCollectorBundleIncomplete, name, err)
		}
	}
	return nil
}

func validateTOMLCollectorCreds(name string, data []byte) error {
	want := `"` + collectorCredsPath + `"`
	for _, line := range strings.Split(string(data), "\n") {
		trimmed := strings.TrimSpace(line)
		if trimmed == "" || strings.HasPrefix(trimmed, "#") || strings.HasPrefix(trimmed, "[") {
			continue
		}
		lhs, rhs, ok := strings.Cut(trimmed, "=")
		if !ok {
			continue
		}
		key := strings.TrimSpace(lhs)
		if isCollectorCredsKey(key) {
			if (key != agentConfigKeyNATSCredsFile && key != collectorCredsFileKey) || !isExactTOMLStringLiteral(rhs, want) {
				return fmt.Errorf("%w: unsupported NATS credentials path in %s", ErrCollectorBundleIncomplete, name)
			}
			continue
		}
		if strings.HasPrefix(strings.TrimSpace(rhs), "{") && tomlInlineCredsKey.MatchString(rhs) {
			return fmt.Errorf("%w: unsupported NATS credentials path in %s", ErrCollectorBundleIncomplete, name)
		}
	}
	return nil
}

func isCollectorCredsKey(key string) bool {
	if idx := strings.LastIndexByte(key, '.'); idx >= 0 {
		key = key[idx+1:]
	}
	key = strings.Trim(strings.TrimSpace(key), `"'`)
	return key == agentConfigKeyNATSCredsFile || key == collectorCredsFileKey
}

func isExactTOMLStringLiteral(rhs, want string) bool {
	rhs = strings.TrimSpace(rhs)
	if !strings.HasPrefix(rhs, want) {
		return false
	}
	rest := strings.TrimSpace(rhs[len(want):])
	return rest == "" || strings.HasPrefix(rest, "#")
}

func collectorHostCertState(certsDir string) (string, error) {
	names := collectorCertNames()
	present := 0
	complete := 0
	for _, name := range names {
		target := filepath.Join(certsDir, name)
		_, err := os.Lstat(target)
		if err != nil && !errors.Is(err, os.ErrNotExist) {
			return "", fmt.Errorf("check collector cert %s: %w", target, err)
		}
		if err == nil {
			present++
		}
		if nonEmptyFileExists(target) {
			complete++
		}
	}
	switch {
	case complete == len(names):
		return hostCertsComplete, nil
	case present > 0:
		return hostCertsPartial, nil
	default:
		return hostCertsAbsent, nil
	}
}

func collectorPreflightError(resp *http.Response, certsDir string) error {
	if resp.StatusCode != http.StatusPreconditionFailed {
		return nil
	}
	switch strings.TrimSpace(resp.Header.Get(preflightErrorHeader)) {
	case preflightHostCertsRequired:
		return fmt.Errorf("%w: host certificates missing in %s", ErrCollectorBundleIncomplete, certsDir)
	case preflightCertsExist:
		return fmt.Errorf("%w: %s. Review and back up installed files before using --force to replace them", ErrCollectorCertsExist, certsDir)
	default:
		return nil
	}
}

func collectorOwner(certsDir, credsDir, configDir string) (fileOwner, error) {
	if os.Geteuid() != 0 {
		return fileOwner{}, nil
	}
	uid, gid, found, err := lookupUserIDs("serviceradar")
	if err != nil {
		return fileOwner{}, fmt.Errorf("look up collector service user: %w", err)
	}
	// A custom destination may be a staging tree with no system account.
	if !found && (filepath.Clean(certsDir) == collectorCertsDir ||
		filepath.Clean(credsDir) == collectorCredsDir ||
		filepath.Clean(configDir) == collectorConfigDir) {
		return fileOwner{}, errCollectorServiceUser
	}
	return fileOwner{uid: uid, gid: gid, assign: found}, nil
}

func validateCollectorCertificates(files bundleFiles, certsDir string, skipOverwrite bool) (bool, error) {
	names := collectorCertNames()
	bundled := 0
	for _, name := range names {
		if data, present := files["certs/"+name]; present {
			if len(data) == 0 {
				return false, fmt.Errorf("%w: empty bundled %s", ErrCollectorBundleIncomplete, name)
			}
			bundled++
		}
	}
	if bundled != 0 && bundled != len(names) {
		return false, fmt.Errorf("%w: partial bundled certificates", ErrCollectorBundleIncomplete)
	}
	state, err := collectorHostCertState(certsDir)
	if err != nil {
		return false, err
	}
	if bundled == 0 && state != hostCertsComplete {
		return false, fmt.Errorf("%w: required host TLS certificates in %s are missing or empty", ErrCollectorBundleIncomplete, certsDir)
	}
	if bundled > 0 && skipOverwrite && state != hostCertsAbsent {
		return false, fmt.Errorf("%w: %s", ErrCollectorCertsExist, certsDir)
	}
	return bundled > 0, nil
}

func nonEmptyFileExists(filePath string) bool {
	info, err := os.Stat(filePath)
	return err == nil && !info.IsDir() && info.Size() > 0
}
