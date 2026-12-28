package edgeonboarding

import (
	"errors"
	"fmt"
	"net/http"
	"os"
	"path/filepath"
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
func expectedCollectorConfigs(signed, override string) []string {
	var names []string
	for _, filename := range []string{signed, override} {
		filename = strings.TrimSpace(filename)
		if filename == "" {
			continue
		}
		names = append(names, filename)
		if filename == "flowgger.toml" || filename == "otel.toml" {
			names = append(names, "log-collector.toml")
		}
	}
	return names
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

type collectorFileOwner struct {
	uid, gid int
	assign   bool
}

func collectorOwner(certsDir, credsDir, configDir string) (collectorFileOwner, error) {
	if os.Geteuid() != 0 {
		return collectorFileOwner{}, nil
	}
	uid, gid, found, err := lookupUserIDs("serviceradar")
	if err != nil {
		return collectorFileOwner{}, fmt.Errorf("look up collector service user: %w", err)
	}
	// A custom destination may be a staging tree with no system account.
	if !found && (filepath.Clean(certsDir) == "/etc/serviceradar/certs" ||
		filepath.Clean(credsDir) == "/etc/serviceradar/creds" ||
		filepath.Clean(configDir) == "/etc/serviceradar") {
		return collectorFileOwner{}, errCollectorServiceUser
	}
	return collectorFileOwner{uid: uid, gid: gid, assign: found}, nil
}

func (owner collectorFileOwner) writeFile(dest string, data []byte, mode os.FileMode) error {
	dir := filepath.Dir(dest)
	if err := os.MkdirAll(dir, 0o755); err != nil {
		return fmt.Errorf("create dir %s: %w", dir, err)
	}
	tmp, err := os.CreateTemp(dir, ".tmp-*")
	if err != nil {
		return fmt.Errorf("create temp file: %w", err)
	}
	tmpName := tmp.Name()
	defer func() { _ = os.Remove(tmpName) }()

	if _, err := tmp.Write(data); err != nil {
		_ = tmp.Close()
		return fmt.Errorf("write temp file: %w", err)
	}
	if err := tmp.Sync(); err != nil {
		_ = tmp.Close()
		return fmt.Errorf("sync temp file: %w", err)
	}
	if err := tmp.Close(); err != nil {
		return fmt.Errorf("close temp file: %w", err)
	}
	if owner.assign {
		if err := os.Lchown(tmpName, owner.uid, owner.gid); err != nil {
			return fmt.Errorf("assign collector service ownership to %s: %w", dest, err)
		}
	}
	if err := os.Chmod(tmpName, mode); err != nil {
		return fmt.Errorf("chmod temp file: %w", err)
	}
	if err := os.Rename(tmpName, dest); err != nil {
		return fmt.Errorf("rename temp file: %w", err)
	}
	return nil
}

func (owner collectorFileOwner) copyFile(src, dest string, mode os.FileMode) error {
	data, err := os.ReadFile(src)
	if err != nil {
		return fmt.Errorf("read %s: %w", src, err)
	}
	if err := owner.writeFile(dest, data, mode); err != nil {
		return fmt.Errorf("write %s: %w", dest, err)
	}
	return nil
}

func validateCollectorCertificates(certsSrc, certsDir string) (bool, error) {
	names := collectorCertNames()
	bundledCount := 0
	for _, name := range names {
		p := filepath.Join(certsSrc, name)
		info, err := os.Stat(p)
		if err != nil {
			if errors.Is(err, os.ErrNotExist) {
				continue
			}
			return false, fmt.Errorf("stat %s: %w", p, err)
		}
		if info.IsDir() || info.Size() == 0 {
			return false, ErrCollectorBundleIncomplete
		}
		bundledCount++
	}

	if bundledCount == len(names) {
		return true, nil
	}
	if bundledCount != 0 {
		return false, ErrCollectorBundleIncomplete
	}

	for _, name := range names {
		if !nonEmptyFileExists(filepath.Join(certsDir, name)) {
			return false, ErrCollectorBundleIncomplete
		}
	}

	return false, nil
}

func nonEmptyFileExists(filePath string) bool {
	info, err := os.Stat(filePath)
	return err == nil && !info.IsDir() && info.Size() > 0
}

func anyFileExists(dir string, names ...string) bool {
	for _, name := range names {
		if fileExists(filepath.Join(dir, name)) {
			return true
		}
	}
	return false
}
