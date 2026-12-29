package edgeonboarding

import (
	"errors"
	"fmt"
	"net/http"
	"os"
	"path/filepath"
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
)

var errCollectorServiceUser = errors.New("install the collector package to create the serviceradar service user before enrollment")

func collectorCertNames() []string {
	return []string{"collector.pem", "collector-key.pem", "ca-chain.pem"}
}

// The signed configuration filename identifies the native input. Both log
// inputs also ship the launcher that selects which one the service runs.
func expectedCollectorConfigs(signed, override string) ([]string, error) {
	var names []string
	if signed != "" {
		if !filepath.IsLocal(signed) || filepath.Base(signed) != signed || signed == "." {
			return nil, ErrCollectorBundleIncomplete
		}
		names = append(names, signed)
		if signed == "flowgger.toml" || signed == "otel.toml" {
			names = append(names, "log-collector.toml")
		}
	}
	if name := strings.TrimSpace(override); name != "" && !slices.Contains(names, name) {
		return nil, fmt.Errorf("%w: --config-file must name the signed input or its launcher", ErrCollectorBundleIncomplete)
	}
	return names, nil
}

func checkCollectorDestinations(configDir, credsPath string, names []string) error {
	for _, name := range names {
		if !filepath.IsLocal(name) || filepath.Base(name) != name {
			return ErrCollectorBundleIncomplete
		}
		if err := checkCollectorTarget(filepath.Join(configDir, name), ErrCollectorConfigExists); err != nil {
			return err
		}
	}
	return checkCollectorTarget(credsPath, ErrCollectorCredsExist)
}

func checkCollectorTarget(target string, conflict error) error {
	_, err := os.Lstat(target)
	switch {
	case errors.Is(err, os.ErrNotExist):
		return nil
	case err != nil:
		return fmt.Errorf("check collector destination %s: %w", target, err)
	default:
		return fmt.Errorf("%w: %s. Review and back up installed files before using --force to replace them", conflict, target)
	}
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
	if !found && (filepath.Clean(certsDir) == "/etc/serviceradar/certs" ||
		filepath.Clean(credsDir) == "/etc/serviceradar/creds" ||
		filepath.Clean(configDir) == "/etc/serviceradar") {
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
