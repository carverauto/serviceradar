package edgeonboarding

import (
	"context"
	"errors"
	"fmt"
	"io"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
)

var (
	ErrBundleDownloadFailed    = errors.New("bundle download failed")
	ErrConfigAlreadyExists     = errors.New("config already exists")
	ErrCertsAlreadyExist       = errors.New("certs already exist")
	ErrBundleMissingConfig     = errors.New("bundle missing config.json")
	ErrBundleMissingCerts      = errors.New("bundle missing certificate files")
	ErrCoreAPIHostRequired     = errors.New("core API host is required")
	errAgentDestinationInvalid = errors.New("invalid agent destination")
)

const (
	defaultAgentCertDir       = canonicalAgentConfig + "/certs"
	defaultAgentOverridesPath = "/etc/serviceradar/kv-overrides.env"
	bundleAgentOverridesName  = "config/agent-env-overrides.env"
	releasePublicKeyEnv       = "SERVICERADAR_AGENT_RELEASE_PUBLIC_KEY"

	// defaultAgentNATSCredsPath is the legacy agent credential location that
	// re-enrollment may move aside during migration. It is not written by the
	// agent enrollment path.
	defaultAgentNATSCredsPath = "/etc/serviceradar/creds/nats-agent.creds"

	// maxAgentAssetBackups caps the number of .bak.<timestamp> backups kept per
	// backed-up path across repeated re-enrollments.
	maxAgentAssetBackups = 5

	agentConfigKeyNATSURL       = "nats_url"
	agentConfigKeyNATSCredsFile = "nats_creds_file"
)

// EnrollOptions controls the agent enrollment workflow.
type EnrollOptions struct {
	Token         string
	CoreHost      string
	HostIP        string
	ConfigPath    string
	CertDir       string
	OverridesPath string
	// NATSCredsPath optionally identifies a legacy agent credential file to
	// move aside during re-enrollment. It is retained for migration tooling;
	// new bundles never install agent NATS credentials.
	NATSCredsPath string
	HTTPClient    *http.Client
	Logf          func(string, ...interface{})
	Errorf        func(string, ...interface{})
	SkipOverwrite bool
	// RestartService restarts the local serviceradar-agent unit after the
	// bundle has been installed. When nil it defaults to restartAgentService,
	// which shells out to `systemctl restart serviceradar-agent`. Tests inject
	// a no-op so enrollment does not touch the host's service manager.
	RestartService func(ctx context.Context) error
}

// EnrollAgentFromToken downloads an edge onboarding bundle and writes agent config + certs.
func EnrollAgentFromToken(ctx context.Context, opts EnrollOptions) error {
	payload, baseURL, err := resolveAgentBundleTarget(opts)
	if err != nil {
		return err
	}

	configPath, err := resolveAgentConfigPath(opts.ConfigPath)
	if err != nil {
		return err
	}
	opts.ConfigPath = configPath

	if err := preflightAgentDestinations(opts); err != nil {
		return err
	}

	bundle, err := downloadAgentBundle(ctx, payload, baseURL, opts)
	if err != nil {
		return err
	}

	return publishAgentBundle(ctx, opts, bundle)
}

func publishAgentBundle(ctx context.Context, opts EnrollOptions, bundle *AgentBundle) error {
	configPath, err := resolveAgentConfigPath(opts.ConfigPath)
	if err != nil {
		return err
	}
	opts.ConfigPath = configPath

	updatedConfig, certDir, err := updateAgentConfig(bundle.ConfigJSON, opts.HostIP, opts.CertDir)
	if err != nil {
		return err
	}

	updatedConfig, err = stripLegacyAgentNATSConfig(updatedConfig)
	if err != nil {
		return err
	}

	// Without an override the bundle can select a different directory.
	if certDir != defaultIfEmpty(opts.CertDir, defaultAgentCertDir) {
		if err := checkAgentCertDestination(certDir); err != nil {
			return err
		}
	}

	overridesPath := resolveAgentOverridesPath(opts.OverridesPath, opts.ConfigPath)
	overrideUpdates := extractEnvOverrides(bundle.EnvOverrides)
	natsCredsPath := resolveAgentNATSCredsPath(opts.NATSCredsPath)

	if err := backupExistingAgentAssets(opts.ConfigPath, certDir, natsCredsPath, opts.Logf); err != nil {
		return err
	}

	if err := installAgentBundle(opts.ConfigPath, certDir, updatedConfig, bundle); err != nil {
		return err
	}
	if err := installHostTrust(filepath.Dir(opts.ConfigPath), updatedConfig, bundle.CAChain); err != nil {
		return err
	}

	if len(overrideUpdates) > 0 {
		if err := writeAgentOverrides(overridesPath, overrideUpdates); err != nil {
			return err
		}
	}

	if err := chownAgentAssets(opts.ConfigPath, certDir, overridesPath, opts.Logf); err != nil {
		return err
	}

	restart := opts.RestartService
	if restart == nil {
		restart = func(ctx context.Context) error {
			return restartAgentService(ctx, opts.Logf)
		}
	}
	if err := restart(ctx); err != nil {
		return err
	}

	if opts.Logf != nil {
		opts.Logf("Agent enrollment complete. Wrote config to %s and certs to %s", opts.ConfigPath, certDir)
	}

	return nil
}

func resolveAgentBundleTarget(opts EnrollOptions) (*tokenPayload, string, error) {
	payload, err := parseOnboardingToken(opts.Token, opts.CoreHost)
	if err != nil {
		return nil, "", fmt.Errorf("parse onboarding token: %w", err)
	}

	baseURL, err := normalizeCoreURL(payload.CoreURL)
	if err != nil {
		return nil, "", fmt.Errorf("resolve core API host: %w", err)
	}

	return payload, baseURL, nil
}

// downloadAgentBundle fetches and unpacks the package's bundle from Core.
func downloadAgentBundle(ctx context.Context, payload *tokenPayload, baseURL string, opts EnrollOptions) (*AgentBundle, error) {
	bundleURL := fmt.Sprintf(
		"%s/api/edge-packages/%s/bundle",
		strings.TrimRight(baseURL, "/"),
		payload.PackageID,
	)

	// The bundle endpoint verifies the full edgepkg-v3 envelope (signature + package +
	// partition binding) via OnboardingToken.decode, so send the raw token, not the bare
	// inner download token. Sending only payload.DownloadToken made the server reject it
	// as :unsupported_token_format (401 "onboarding token invalid").
	req, err := newBundleDownloadRequest(ctx, bundleURL, payload.rawToken)
	if err != nil {
		return nil, err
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

	if resp.StatusCode != http.StatusOK {
		body, _ := io.ReadAll(io.LimitReader(resp.Body, 2048))
		return nil, fmt.Errorf("%w (%s): %s", ErrBundleDownloadFailed, resp.Status, strings.TrimSpace(string(body)))
	}

	return ReadAgentBundle(resp.Body)
}

// backupExistingAgentAssets backs up the agent certificates, legacy credentials,
// and config an enrollment is about to replace.
func backupExistingAgentAssets(configPath, certDir, natsCredsPath string, logf func(string, ...interface{})) error {
	backupDir, err := backupAgentCertificates(certDir)
	if err != nil {
		return err
	}
	if logf != nil && backupDir != "" {
		logf("Existing agent certs backed up to %s", backupDir)
	}
	if err := backupLegacyAgentNATSCreds(configPath, natsCredsPath, logf); err != nil {
		return err
	}
	configExists, err := existingDestinationFile(configPath, errAgentDestinationInvalid)
	if err != nil {
		return err
	}
	if configExists {
		backupPath, err := backupFile(configPath)
		if err != nil {
			return err
		}
		if logf != nil && backupPath != "" {
			logf("Existing agent config backed up to %s", backupPath)
		}
	}

	return nil
}

// installAgentBundle atomically writes the agent config and the bundle's
// certificate, key and CA chain.
func installAgentBundle(configPath, certDir string, config []byte, bundle *AgentBundle) error {
	if err := writeFileAtomic(configPath, config, 0644); err != nil {
		return fmt.Errorf("write agent config: %w", err)
	}

	if err := os.MkdirAll(certDir, 0755); err != nil {
		return fmt.Errorf("create cert dir: %w", err)
	}

	if err := writeFileAtomic(filepath.Join(certDir, "component.pem"), bundle.ComponentCert, 0644); err != nil {
		return fmt.Errorf("write component cert: %w", err)
	}
	if err := writeFileAtomic(filepath.Join(certDir, "component-key.pem"), bundle.ComponentKey, 0600); err != nil {
		return fmt.Errorf("write component key: %w", err)
	}
	if err := writeFileAtomic(filepath.Join(certDir, "ca-chain.pem"), bundle.CAChain, 0644); err != nil {
		return fmt.Errorf("write CA chain: %w", err)
	}

	return nil
}

// AgentBundle holds the configuration and credentials for one agent enrollment.
type AgentBundle struct {
	ConfigJSON    []byte
	ComponentCert []byte
	ComponentKey  []byte
	CAChain       []byte
	EnvOverrides  []byte
}

// ReadAgentBundle selects agent files from an operator-provided or downloaded archive.
// It does not authenticate the source or execute any packaged scripts.
func ReadAgentBundle(reader io.Reader) (*AgentBundle, error) {
	files, err := readBundleArchive(reader, []string{
		"config/config.json", "certs/component.pem", "certs/component-key.pem", "certs/ca-chain.pem",
		bundleAgentOverridesName,
	})
	if err != nil {
		return nil, err
	}
	payload := &AgentBundle{
		ConfigJSON:    files["config/config.json"],
		ComponentCert: files["certs/component.pem"],
		ComponentKey:  files["certs/component-key.pem"],
		CAChain:       files["certs/ca-chain.pem"],
		EnvOverrides:  files[bundleAgentOverridesName],
	}

	if len(payload.ConfigJSON) == 0 {
		return nil, ErrBundleMissingConfig
	}
	if len(payload.ComponentCert) == 0 || len(payload.ComponentKey) == 0 || len(payload.CAChain) == 0 {
		return nil, ErrBundleMissingCerts
	}

	return payload, nil
}

func normalizeCoreURL(raw string) (string, error) {
	return normalizeBaseURL(raw)
}

// agentRestartCommand is the command that restarts the installed agent service
// on goos: the systemd unit on Linux, the launchd job the macOS installer loads,
// the ServiceRadarAgent service the Windows MSI installs.
// It returns nil where no service manager is known.
func agentRestartCommand(goos string) []string {
	switch goos {
	case "linux":
		return []string{"systemctl", "restart", "serviceradar-agent"}
	case "darwin":
		return []string{"launchctl", "kickstart", "-k", "system/com.serviceradar.agent"}
	case "windows":
		// Restart-Service also starts a stopped service: the MSI leaves it stopped
		// until the agent is enrolled.
		return []string{"powershell.exe", "-NoProfile", "-NonInteractive", "-Command", "Restart-Service -Name ServiceRadarAgent"}
	default:
		return nil
	}
}

func restartAgentService(ctx context.Context, logf func(string, ...interface{})) error {
	argv := agentRestartCommand(runtime.GOOS)
	if argv == nil {
		if logf != nil {
			logf("No known service manager on %s; restart serviceradar-agent to apply the new config", runtime.GOOS)
		}
		return nil
	}

	if _, err := exec.LookPath(argv[0]); err != nil {
		if logf != nil {
			logf("%s not found; skipping agent restart", argv[0])
		}
		return nil
	}

	cmd := exec.CommandContext(ctx, argv[0], argv[1:]...)
	output, err := cmd.CombinedOutput()
	if err != nil {
		return fmt.Errorf("restart serviceradar-agent (%s): %w: %s", strings.Join(argv, " "), err, strings.TrimSpace(string(output)))
	}

	if logf != nil {
		logf("Restarted serviceradar-agent")
	}

	return nil
}
