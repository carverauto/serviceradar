package edgeonboarding

import (
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"time"
)

func agentCertNames() []string {
	return []string{"component.pem", "component-key.pem", "ca-chain.pem"}
}

func resolveAgentConfigPath(configPath string) (string, error) {
	trimmed := strings.TrimSpace(configPath)
	if trimmed == "" {
		return "", fmt.Errorf("%w: config path is required", errAgentDestinationInvalid)
	}
	absPath, err := filepath.Abs(trimmed)
	if err != nil {
		return "", fmt.Errorf("%w: resolve config path %s: %w", errAgentDestinationInvalid, configPath, err)
	}
	return absPath, nil
}

func preflightAgentDestinations(opts EnrollOptions) error {
	configPath, err := resolveAgentConfigPath(opts.ConfigPath)
	if err != nil {
		return err
	}
	configDir := filepath.Dir(configPath)
	if err := checkAgentTrustDestination(configDir); err != nil {
		return err
	}
	if err := checkDestinationDir(configDir, errAgentDestinationInvalid); err != nil {
		return err
	}
	if err := checkDestinationTarget(configPath, nil, errAgentDestinationInvalid, false); err != nil {
		return err
	}
	live, err := readAgentConfigMap(configPath)
	if err != nil {
		return fmt.Errorf("%w: %w", errAgentDestinationInvalid, err)
	}

	natsCredsPath := resolveAgentNATSCredsPath(opts.NATSCredsPath)
	for _, path := range legacyAgentNATSCredsCandidates(live, natsCredsPath) {
		exists, err := existingDestinationFile(path, errAgentDestinationInvalid)
		if err != nil {
			return err
		}
		if !exists {
			continue
		}
		if err := checkDestinationDir(filepath.Dir(path), errAgentDestinationInvalid); err != nil {
			return err
		}
	}

	if err := checkAgentCertDestination(defaultIfEmpty(opts.CertDir, defaultAgentCertDir)); err != nil {
		return err
	}

	return nil
}

func checkAgentTrustDestination(configDir string) error {
	if err := checkHostTrustPaths(configDir); err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return nil // The config directory probe covers creation.
		}
		return fmt.Errorf("%w: %w", errAgentDestinationInvalid, err)
	}
	dir := filepath.Join(configDir, hostTrustDirName)
	if err := checkDestinationDir(dir, errAgentDestinationInvalid); err != nil {
		return err
	}
	for _, name := range []string{hostTrustCAName, hostTrustIdentityName} {
		if err := checkDestinationTarget(filepath.Join(dir, name), nil, errAgentDestinationInvalid, false); err != nil {
			return err
		}
	}
	return nil
}

func resolveAgentCertDir(certDir string) (string, error) {
	trimmed := strings.TrimSpace(certDir)
	if trimmed == "" {
		return "", nil
	}
	absCertDir, err := filepath.Abs(trimmed)
	if err != nil {
		return "", fmt.Errorf("resolve certificate directory %s: %w", certDir, err)
	}
	return absCertDir, nil
}

func checkAgentCertDestination(certDir string) error {
	absCertDir, err := resolveAgentCertDir(certDir)
	if err != nil {
		return fmt.Errorf("%w: %w", errAgentDestinationInvalid, err)
	}
	if absCertDir == "" {
		return fmt.Errorf("%w: certificate directory is required", errAgentDestinationInvalid)
	}
	if err := checkDestinationDir(absCertDir, errAgentDestinationInvalid); err != nil {
		return err
	}
	hasExisting := false
	for _, name := range agentCertNames() {
		target := filepath.Join(absCertDir, name)
		if err := checkDestinationTarget(target, nil, errAgentDestinationInvalid, false); err != nil {
			return err
		}
		f, err := os.Open(target)
		if errors.Is(err, os.ErrNotExist) {
			continue
		}
		if err != nil {
			return fmt.Errorf("%w: read agent certificate %s: %w", errAgentDestinationInvalid, name, err)
		}
		info, statErr := f.Stat()
		_ = f.Close()
		if statErr != nil {
			return fmt.Errorf("%w: stat agent certificate %s: %w", errAgentDestinationInvalid, name, statErr)
		}
		if info.IsDir() {
			return fmt.Errorf("%w: %s is a directory", errAgentDestinationInvalid, target)
		}
		hasExisting = true
	}
	if hasExisting {
		if err := checkDestinationDir(filepath.Dir(absCertDir), errAgentDestinationInvalid); err != nil {
			return err
		}
	}
	return nil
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

// The certificate directory can be a separate mount shared with collectors.
// Snapshot only the agent files, leaving every active file in place.
func backupAgentCertificates(certDir string) (string, error) {
	absCertDir, err := resolveAgentCertDir(certDir)
	if err != nil {
		return "", err
	}
	backup := backupName(absCertDir)
	if backup == "" {
		return "", nil
	}
	created := false
	for _, name := range agentCertNames() {
		src := filepath.Join(absCertDir, name)
		data, err := os.ReadFile(src)
		if os.IsNotExist(err) {
			continue
		}
		if err != nil {
			if created {
				_ = os.RemoveAll(backup)
			}
			return "", fmt.Errorf("read agent certificate %s: %w", name, err)
		}
		if !created {
			if err := os.Mkdir(backup, 0o700); err != nil {
				return "", fmt.Errorf("create agent certificate backup: %w", err)
			}
			created = true
		}
		if err := writeFileAtomic(filepath.Join(backup, name), data, 0o600); err != nil {
			_ = os.RemoveAll(backup)
			return "", fmt.Errorf("back up agent certificate %s: %w", name, err)
		}
	}
	if !created {
		return "", nil
	}
	pruneOldBackups(absCertDir)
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
	return fmt.Sprintf("%s.bak.%s", filepath.Clean(path), ts)
}

func chownAgentAssets(configPath, certDir, overridesPath string, logf func(string, ...interface{})) error {
	if os.Geteuid() != 0 {
		return nil
	}

	owner, _, err := lookupServiceOwner()
	if err != nil {
		return err
	}
	if !owner.assign {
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
		if err := os.Chown(path, owner.uid, owner.gid); err != nil {
			return fmt.Errorf("chown %s: %w", path, err)
		}
	}

	if logf != nil {
		logf("Updated ownership for agent config/certs to serviceradar")
	}

	return nil
}
