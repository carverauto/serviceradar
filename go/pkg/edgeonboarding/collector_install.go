package edgeonboarding

import (
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"os"
	"path/filepath"
	"slices"
	"strings"

	"github.com/BurntSushi/toml"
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
)

var (
	errCollectorServiceUser        = errors.New("install the collector package to create the serviceradar service user before enrollment")
	errCollectorDestinationInvalid = errors.New("invalid collector destination")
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

func (dest *collectorInstall) checkDestinations(probe bool) error {
	// With --force the server may send replacement certificates. Without
	// it, a complete host-provisioned set will only be read.
	for _, dir := range []struct {
		path     string
		writable bool
	}{
		{dest.configDir, probe},
		{filepath.Dir(dest.credsPath), probe},
		{dest.certsDir, probe && (!dest.skipOverwrite || dest.hostCerts != hostCertsComplete)},
	} {
		if err := checkCollectorDir(dir.path, dir.writable); err != nil {
			return err
		}
	}
	for _, name := range dest.configs {
		if err := checkCollectorTarget(filepath.Join(dest.configDir, name), ErrCollectorConfigExists, dest.skipOverwrite); err != nil {
			return err
		}
	}
	if err := checkCollectorTarget(dest.credsPath, ErrCollectorCredsExist, dest.skipOverwrite); err != nil {
		return err
	}
	for _, name := range collectorCertNames() {
		if err := checkCollectorTarget(filepath.Join(dest.certsDir, name), nil, false); err != nil {
			return err
		}
	}
	return nil
}

func checkCollectorDir(dir string, probe bool) error {
	for cur := filepath.Clean(dir); ; cur = filepath.Dir(cur) {
		info, err := os.Stat(cur)
		if err == nil {
			if !info.IsDir() {
				return fmt.Errorf("%w: %s is not a directory", errCollectorDestinationInvalid, cur)
			}
			if !probe {
				return nil
			}
			// Probe the nearest existing directory with the same operation
			// as writeFile. Mode bits alone miss read-only mounts.
			file, err := os.CreateTemp(cur, ".srctl-check-*")
			if err == nil {
				err = errors.Join(file.Close(), os.Remove(file.Name()))
			}
			if err != nil {
				return fmt.Errorf("%w: write directory %s: %w", errCollectorDestinationInvalid, dir, err)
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

// Inspect only the NATS identity selected by each native input. Other
// settings and comments stay byte-for-byte intact in the installed file.
func validateCollectorConfig(primary, name string, data []byte, want string) error {
	// Struct decoders fold case, but the native collectors use exact keys.
	var settings map[string]any
	var err error
	switch name {
	case "trapd.json", "flow-collector.json":
		err = json.Unmarshal(data, &settings)
	default:
		err = toml.Unmarshal(data, &settings)
	}
	if err != nil {
		return fmt.Errorf("%w: invalid configuration in %s: %w", ErrCollectorBundleIncomplete, name, err)
	}

	key := agentConfigKeyNATSCredsFile
	switch name {
	case collectorSyslogConfig:
		settings, _ = settings["output"].(map[string]any)
	case collectorOTELConfig, "log-collector.toml":
		if name == "log-collector.toml" {
			rules, exists := settings["rules"]
			if !exists && primary == collectorOTELConfig {
				return nil
			}
			settings, _ = rules.(map[string]any)
		}
		settings, _ = settings["nats"].(map[string]any)
		key = "creds_file"
	}
	if got, _ := settings[key].(string); got != want {
		return fmt.Errorf("%w: missing or incorrect NATS credentials path in %s", ErrCollectorBundleIncomplete, name)
	}
	return nil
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
