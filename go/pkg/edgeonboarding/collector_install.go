package edgeonboarding

import (
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
)

var errCollectorServiceUser = errors.New("install the collector package to create the serviceradar service user before enrollment")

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

type collectorFileOwner struct {
	uid, gid int
	assign   bool
}

func collectorOwner(certsDir, credsDir string) (collectorFileOwner, error) {
	if os.Geteuid() != 0 {
		return collectorFileOwner{}, nil
	}
	uid, gid, found, err := lookupUserIDs("serviceradar")
	if err != nil {
		return collectorFileOwner{}, fmt.Errorf("look up collector service user: %w", err)
	}
	// A custom destination may be a staging tree with no system account.
	if !found && (filepath.Clean(certsDir) == "/etc/serviceradar/certs" || filepath.Clean(credsDir) == "/etc/serviceradar/creds") {
		return collectorFileOwner{}, errCollectorServiceUser
	}
	return collectorFileOwner{uid: uid, gid: gid, assign: found}, nil
}

func (owner collectorFileOwner) copyPrivate(source, dest string) error {
	if err := copyFileAtomic(source, dest, 0o600); err != nil {
		return err
	}
	if owner.assign {
		if err := os.Lchown(dest, owner.uid, owner.gid); err != nil {
			return fmt.Errorf("assign collector service ownership to %s: %w", dest, err)
		}
	}
	return nil
}

func copyFileAtomic(src, dest string, mode os.FileMode) error {
	data, err := os.ReadFile(src)
	if err != nil {
		return fmt.Errorf("read %s: %w", src, err)
	}
	if err := writeFileAtomic(dest, data, mode); err != nil {
		return fmt.Errorf("write %s: %w", dest, err)
	}
	return nil
}
