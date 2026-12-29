package cli

import (
	"context"
	"fmt"
	"strings"

	"github.com/carverauto/serviceradar/go/pkg/edgeonboarding"
)

// RunEnroll handles the enroll subcommand.
func RunEnroll(cfg *CmdConfig) error {
	if isGNMICollectorType(cfg.CollectorType) {
		return runGNMIEnroll(cfg)
	}

	token := strings.TrimSpace(cfg.EnrollToken)

	logf := func(format string, args ...interface{}) {
		fmt.Printf(format+"\n", args...)
	}

	collector := edgeonboarding.CollectorEnrollOptions{
		ConfigDir:     cfg.EnrollConfigDir,
		ConfigFile:    cfg.EnrollConfigFile,
		CertsDir:      cfg.EnrollCertDir,
		CredsDir:      cfg.EnrollCredsDir,
		SkipOverwrite: !cfg.EnrollForce,
		Logf:          logf,
	}
	if cfg.EnrollCollectorBundle != "" {
		if token != "" {
			return errEnrollSource
		}
		if strings.TrimSpace(cfg.EnrollConfigFile) == "" {
			return errEnrollBundleConfig
		}

		return edgeonboarding.InstallCollectorBundle(cfg.EnrollCollectorBundle, collector)
	}

	if token == "" {
		return errEnrollSource
	}

	if edgeonboarding.IsStructuredToken(token) && strings.TrimSpace(cfg.EnrollConfigFile) != "" {
		return errEnrollCollectorToken
	}

	client, err := edgeonboarding.BuildHTTPClient(cfg.EnrollCAFile)
	if err != nil {
		return err
	}

	if edgeonboarding.IsStructuredToken(token) {
		opts := edgeonboarding.EnrollOptions{
			Token:         token,
			CoreHost:      cfg.EnrollCoreURL,
			HostIP:        cfg.EnrollHostIP,
			ConfigPath:    cfg.EnrollConfigPath,
			CertDir:       cfg.EnrollCertDir,
			HTTPClient:    client,
			SkipOverwrite: !cfg.EnrollForce,
			Logf:          logf,
		}

		return edgeonboarding.EnrollAgentFromToken(context.Background(), opts)
	}

	collector.Token = token
	collector.BaseURL = cfg.EnrollCoreURL
	collector.HTTPClient = client

	return edgeonboarding.EnrollCollectorFromToken(context.Background(), collector)
}
