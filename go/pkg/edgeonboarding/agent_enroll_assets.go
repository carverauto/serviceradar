package edgeonboarding

import (
	"fmt"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"time"
)

func anyCertExists(certDir string) bool {
	if certDir == "" {
		return false
	}

	paths := []string{
		filepath.Join(certDir, "component.pem"),
		filepath.Join(certDir, "component-key.pem"),
		filepath.Join(certDir, "ca-chain.pem"),
	}

	for _, path := range paths {
		if fileExists(path) {
			return true
		}
	}

	return false
}

func backupFile(path string) (string, error) {
	backup := backupName(path)
	if backup == "" {
		return "", nil
	}
	if err := os.Rename(path, backup); err != nil {
		return "", fmt.Errorf("backup file %s: %w", path, err)
	}
	pruneOldBackups(path)
	return backup, nil
}

func backupDirectory(path string) (string, error) {
	if _, err := os.Stat(path); err != nil {
		if os.IsNotExist(err) {
			return "", nil
		}
		return "", fmt.Errorf("stat dir %s: %w", path, err)
	}
	backup := backupName(path)
	if backup == "" {
		return "", nil
	}
	if err := os.Rename(path, backup); err != nil {
		return "", fmt.Errorf("backup dir %s: %w", path, err)
	}
	pruneOldBackups(path)
	return backup, nil
}

func pruneOldBackups(path string) {
	clean := filepath.Clean(path)
	dir := filepath.Dir(clean)
	prefix := filepath.Base(clean) + ".bak."
	entries, err := os.ReadDir(dir)
	if err != nil {
		return
	}
	var backups []string
	for _, entry := range entries {
		name := entry.Name()
		if !strings.HasPrefix(name, prefix) {
			continue
		}
		suffix := strings.TrimPrefix(name, prefix)
		if _, err := time.Parse("20060102-150405", suffix); err != nil {
			continue
		}
		backups = append(backups, name)
	}
	if len(backups) <= maxAgentAssetBackups {
		return
	}
	slices.Sort(backups)
	for _, name := range backups[:len(backups)-maxAgentAssetBackups] {
		_ = os.RemoveAll(filepath.Join(dir, name))
	}
}

func backupName(path string) string {
	if strings.TrimSpace(path) == "" {
		return ""
	}
	ts := time.Now().UTC().Format("20060102-150405")
	return fmt.Sprintf("%s.bak.%s", path, ts)
}

func chownAgentAssets(configPath, certDir, overridesPath string, logf func(string, ...interface{})) error {
	if os.Geteuid() != 0 {
		return nil
	}

	uid, gid, ok, err := lookupUserIDs("serviceradar")
	if err != nil {
		return err
	}
	if !ok {
		if logf != nil {
			logf("serviceradar user not found; skipping ownership update")
		}
		return nil
	}

	paths := []string{
		configPath,
		certDir,
		overridesPath,
		filepath.Join(certDir, "component.pem"),
		filepath.Join(certDir, "component-key.pem"),
		filepath.Join(certDir, "ca-chain.pem"),
	}

	for _, path := range paths {
		if strings.TrimSpace(path) == "" {
			continue
		}
		if _, err := os.Stat(path); err != nil {
			if os.IsNotExist(err) {
				continue
			}
			return fmt.Errorf("stat %s: %w", path, err)
		}
		if err := os.Chown(path, uid, gid); err != nil {
			return fmt.Errorf("chown %s: %w", path, err)
		}
	}

	if logf != nil {
		logf("Updated ownership for agent config/certs to serviceradar")
	}

	return nil
}
