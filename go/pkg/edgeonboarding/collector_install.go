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
	"slices"
	"strconv"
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
	errExpectedJSONObject          = errors.New("expected JSON object")
	errExpectedJSONKey             = errors.New("expected JSON object key")
	errDuplicateJSONKey            = errors.New("duplicate JSON key")
	errTrailingJSONContent         = errors.New("unexpected trailing JSON content")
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

func (dest *collectorInstall) checkAccessibleDir(dir string) (string, error) {
	cur, err := existingDestinationDir(dir, errCollectorDestinationInvalid)
	if err != nil {
		return "", err
	}
	if !dest.owner.canTraverseDir(cur) {
		return "", fmt.Errorf("%w: collector service user cannot traverse directory %s", errCollectorDestinationInvalid, cur)
	}
	return cur, nil
}

// Check group assignment on a disposable child before redeeming the token.
// A writable ancestor alone does not prove a new directory is usable.
func (dest *collectorInstall) probeDir(existing, requested string) error {
	if !dest.owner.assign || existing == filepath.Clean(requested) {
		return probeDestinationDir(existing, requested, errCollectorDestinationInvalid)
	}
	tmp, err := os.MkdirTemp(existing, ".srctl-check-*")
	if err != nil {
		return fmt.Errorf("%w: create directory under %s: %w", errCollectorDestinationInvalid, existing, err)
	}
	if err = dest.owner.setDirectoryAccess(tmp); err == nil {
		_, err = dest.checkAccessibleDir(tmp)
	}
	if err = errors.Join(err, os.Remove(tmp)); err != nil {
		return fmt.Errorf("%w: prepare directory %s: %w", errCollectorDestinationInvalid, requested, err)
	}
	return nil
}

func (dest *collectorInstall) checkDestinations(probe bool) error {
	for _, dir := range []string{dest.configDir, filepath.Dir(dest.credsPath)} {
		cur, err := dest.checkAccessibleDir(dir)
		if err != nil {
			return err
		}
		if probe {
			if err := dest.probeDir(cur, dir); err != nil {
				return err
			}
		}
	}
	certsExisting, err := dest.checkAccessibleDir(dest.certsDir)
	if err != nil {
		return err
	}
	if probe {
		certsWriteErr := dest.probeDir(certsExisting, dest.certsDir)
		if certsWriteErr != nil && dest.hostCerts != hostCertsComplete {
			return certsWriteErr
		}
		dest.certsWriteErr = certsWriteErr
	}
	for _, name := range dest.configs {
		if err := checkDestinationTarget(filepath.Join(dest.configDir, name), ErrCollectorConfigExists, errCollectorDestinationInvalid, dest.skipOverwrite); err != nil {
			return err
		}
	}
	if err := checkDestinationTarget(dest.credsPath, ErrCollectorCredsExist, errCollectorDestinationInvalid, dest.skipOverwrite); err != nil {
		return err
	}
	for _, name := range collectorCertNames() {
		if err := checkDestinationTarget(filepath.Join(dest.certsDir, name), nil, errCollectorDestinationInvalid, false); err != nil {
			return err
		}
	}
	return nil
}

// Inspect the launcher selection and each native input's NATS identity. Other
// settings and comments stay byte-for-byte intact in the installed file.
func validateCollectorConfig(primaryPath, name string, data []byte, want string) error {
	// Struct decoders fold case, but the native collectors use exact keys.
	var settings map[string]any
	var err error
	switch name {
	case "trapd.json", "flow-collector.json":
		settings, err = decodeCollectorJSON(data)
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
			if err := validateLogLauncher(settings, primaryPath); err != nil {
				return err
			}
			rules, exists := settings["rules"]
			if !exists && filepath.Base(primaryPath) == collectorOTELConfig {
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

// The native launcher defaults both inputs to enabled and resolves omitted
// paths under /etc/serviceradar, even when srctl installs elsewhere.
func validateLogLauncher(settings map[string]any, primaryPath string) error {
	primary := filepath.Base(primaryPath)
	for _, name := range []string{collectorSyslogConfig, collectorOTELConfig} {
		input := strings.TrimSuffix(name, ".toml")
		section, ok := settings[input].(map[string]any)
		if !ok && settings[input] != nil {
			return fmt.Errorf("%w: invalid %s launcher settings", ErrCollectorBundleIncomplete, input)
		}
		enabled, exists := section["enabled"]
		if !exists {
			enabled = true
		}
		if enabled != (name == primary) {
			return fmt.Errorf("%w: launcher must enable only %s", ErrCollectorBundleIncomplete, primary)
		}
		if name != primary {
			continue
		}
		path, exists := section["config_file"]
		if !exists {
			path = collectorConfigDir + "/" + name
		}
		if path != primaryPath {
			return fmt.Errorf("%w: incorrect %s.config_file in launcher", ErrCollectorBundleIncomplete, input)
		}
	}
	return nil
}

func decodeCollectorJSON(data []byte) (map[string]any, error) {
	dec := json.NewDecoder(bytes.NewReader(data))
	tok, err := dec.Token()
	if err != nil {
		return nil, err
	}
	if delim, ok := tok.(json.Delim); !ok || delim != '{' {
		return nil, errExpectedJSONObject
	}
	settings := make(map[string]any)
	for dec.More() {
		keyTok, err := dec.Token()
		if err != nil {
			return nil, err
		}
		key, ok := keyTok.(string)
		if !ok {
			return nil, errExpectedJSONKey
		}
		var value any
		if err := dec.Decode(&value); err != nil {
			return nil, err
		}
		if _, exists := settings[key]; exists && key == agentConfigKeyNATSCredsFile {
			return nil, fmt.Errorf("%w %q", errDuplicateJSONKey, key)
		}
		settings[key] = value
	}
	if _, err := dec.Token(); err != nil {
		return nil, err
	}
	if _, err := dec.Token(); !errors.Is(err, io.EOF) {
		return nil, errTrailingJSONContent
	}
	return settings, nil
}

func (dest *collectorInstall) hostCertState() (string, error) {
	names := collectorCertNames()
	present := 0
	complete := 0
	for _, name := range names {
		target := filepath.Join(dest.certsDir, name)
		_, err := os.Lstat(target)
		if err != nil && !errors.Is(err, os.ErrNotExist) {
			return "", fmt.Errorf("check collector cert %s: %w", target, err)
		}
		if err == nil {
			present++
		}
		if dest.owner.readableNonEmptyFile(target) {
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

func collectorPreflightError(resp *http.Response, dest *collectorInstall) error {
	if resp.StatusCode != http.StatusPreconditionFailed {
		return nil
	}
	switch strings.TrimSpace(resp.Header.Get(preflightErrorHeader)) {
	case preflightHostCertsRequired:
		return fmt.Errorf("%w: host certificates missing in %s", ErrCollectorBundleIncomplete, dest.certsDir)
	case preflightCertsExist:
		if !dest.skipOverwrite && dest.certsWriteErr != nil {
			return dest.certsWriteErr
		}
		return fmt.Errorf("%w: %s. Review and back up installed files before using --force to replace them", ErrCollectorCertsExist, dest.certsDir)
	default:
		return nil
	}
}

func collectorOwner(certsDir, credsDir, configDir string) (fileOwner, error) {
	if os.Geteuid() != 0 {
		return fileOwner{}, nil
	}
	owner, account, err := lookupServiceOwner()
	if err != nil {
		return fileOwner{}, fmt.Errorf("look up collector service user: %w", err)
	}
	// A custom destination may be a staging tree with no system account.
	if !owner.assign && (filepath.Clean(certsDir) == collectorCertsDir ||
		filepath.Clean(credsDir) == collectorCredsDir ||
		filepath.Clean(configDir) == collectorConfigDir) {
		return fileOwner{}, errCollectorServiceUser
	}
	if !owner.assign {
		return owner, nil
	}
	groups, err := account.GroupIds()
	if err != nil {
		return fileOwner{}, fmt.Errorf("look up collector groups: %w", err)
	}
	for _, group := range groups {
		gid, err := strconv.Atoi(group)
		if err != nil {
			return fileOwner{}, fmt.Errorf("parse collector group: %w", err)
		}
		owner.groups = append(owner.groups, gid)
	}
	return owner, nil
}

func (dest *collectorInstall) validateCertificates(files bundleFiles) (bool, error) {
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
	state, err := dest.hostCertState()
	if err != nil {
		return false, err
	}
	if bundled == 0 && state != hostCertsComplete {
		return false, fmt.Errorf("%w: required host TLS certificates in %s are missing or empty, or the collector cannot read them", ErrCollectorBundleIncomplete, dest.certsDir)
	}
	if bundled > 0 && dest.skipOverwrite && state != hostCertsAbsent {
		return false, fmt.Errorf("%w: %s", ErrCollectorCertsExist, dest.certsDir)
	}
	return bundled > 0, nil
}

func (owner fileOwner) readableNonEmptyFile(filePath string) bool {
	info, err := os.Stat(filePath)
	if err != nil || !info.Mode().IsRegular() || info.Size() == 0 || !owner.canReadCert(filePath, info) {
		return false
	}
	f, err := os.Open(filePath)
	if err != nil {
		return false
	}
	defer func() { _ = f.Close() }()
	var buf [1]byte
	n, err := f.Read(buf[:])
	return n > 0 && err == nil
}
