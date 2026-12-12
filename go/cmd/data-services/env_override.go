package main

import (
	"context"
	"errors"
	"fmt"
	"net"
	"os"
	"strings"
	"time"

	"github.com/carverauto/serviceradar/go/pkg/config"
	cfgbootstrap "github.com/carverauto/serviceradar/go/pkg/config/bootstrap"
	"github.com/carverauto/serviceradar/go/pkg/datasvc"
	"github.com/carverauto/serviceradar/go/pkg/models"
)

const (
	defaultDatasvcConfigPath = "/etc/serviceradar/datasvc.json"
	waitForNATSAttempts      = 30
	waitForNATSInterval      = 2 * time.Second
	waitForNATSDialTimeout   = 2 * time.Second
)

var errWaitForNATSTimeout = errors.New("timed out waiting for NATS")

func resolveConfigPath(flagValue string, flagExplicit bool, lookup func(string) (string, bool)) string {
	if flagExplicit && strings.TrimSpace(flagValue) != "" {
		return flagValue
	}
	if envPath, ok := lookup("CONFIG_PATH"); ok && strings.TrimSpace(envPath) != "" {
		return strings.TrimSpace(envPath)
	}
	if strings.TrimSpace(flagValue) != "" {
		return flagValue
	}
	return defaultDatasvcConfigPath
}

func applyEnvOverrides(cfg *datasvc.Config, lookup func(string) (string, bool)) {
	if v, ok := lookup("DATASVC_LISTEN_ADDR"); ok && v != "" {
		cfg.ListenAddr = v
	}
	if v := firstNonEmpty(lookup, "DATASVC_NATS_URL", "NATS_URL"); v != "" {
		cfg.NATSURL = v
	}
	if v := firstNonEmpty(lookup, "DATASVC_NATS_CREDS_FILE", "NATS_CREDS_FILE"); v != "" {
		cfg.NATSCredsFile = v
	}
	if v, ok := lookup("DATASVC_BUCKET"); ok && v != "" {
		cfg.Bucket = v
	}
	if v, ok := lookup("DATASVC_DOMAIN"); ok {
		cfg.Domain = v
	}
	if v, ok := lookup("DATASVC_SECURITY_MODE"); ok && v != "" {
		if cfg.Security == nil {
			cfg.Security = &models.SecurityConfig{}
		}
		cfg.Security.Mode = models.SecurityMode(v)
	}
	if v, ok := lookup("DATASVC_DISABLE_NATS_SECURITY"); ok && strings.EqualFold(v, "true") {
		cfg.NATSSecurity = nil
	}
}

func firstNonEmpty(lookup func(string) (string, bool), keys ...string) string {
	for _, key := range keys {
		if v, ok := lookup(key); ok && v != "" {
			return v
		}
	}
	return ""
}

func resolveNATSWaitTarget(lookup func(string) (string, bool)) string {
	host := ""
	if v, ok := lookup("NATS_HOST"); ok && strings.TrimSpace(v) != "" {
		host = strings.TrimSpace(v)
	} else if k8sHost, ok := lookup("KUBERNETES_SERVICE_HOST"); ok && strings.TrimSpace(k8sHost) != "" {
		host = "serviceradar-nats"
	} else {
		host = "nats"
	}

	port := "4222"
	if v, ok := lookup("NATS_PORT"); ok && strings.TrimSpace(v) != "" {
		port = strings.TrimSpace(v)
	}

	return net.JoinHostPort(host, port)
}

func waitForNATSIfConfigured(ctx context.Context, lookup func(string) (string, bool)) error {
	waitVal, ok := lookup("WAIT_FOR_NATS")
	if !ok || strings.TrimSpace(waitVal) == "" {
		return nil
	}

	target := resolveNATSWaitTarget(lookup)
	return waitForTCPPort(ctx, target, waitForNATSAttempts, waitForNATSInterval, waitForNATSDialTimeout)
}

func waitForTCPPort(ctx context.Context, target string, attempts int, interval, timeout time.Duration) error {
	dialer := &net.Dialer{Timeout: timeout}
	var lastErr error
	for attempt := 1; attempt <= attempts; attempt++ {
		conn, err := dialer.DialContext(ctx, "tcp", target)
		if err == nil {
			_ = conn.Close()
			return nil
		}
		lastErr = err
		if attempt == attempts {
			break
		}
		select {
		case <-ctx.Done():
			return ctx.Err()
		case <-time.After(interval):
		}
	}
	return fmt.Errorf("%w at %s: %w", errWaitForNATSTimeout, target, lastErr)
}

func serviceOptions(configPath string, lookup func(string) (string, bool)) cfgbootstrap.ServiceOptions {
	return cfgbootstrap.ServiceOptions{
		ConfigPath:   configPath,
		DisableWatch: true,
		Overrides: func(cfg interface{}) {
			if c, ok := cfg.(*datasvc.Config); ok {
				applyEnvOverrides(c, lookup)
			}
		},
	}
}

func healthcheckTargetAddr(ctx context.Context, configPath string, lookup func(string) (string, bool)) (string, error) {
	desc, ok := config.ServiceDescriptorFor("datasvc")
	if !ok {
		return "", errDatasvcDescriptorMissing
	}

	var cfg datasvc.Config
	if _, err := cfgbootstrap.Service(ctx, desc, &cfg, serviceOptions(configPath, lookup)); err != nil {
		return "", fmt.Errorf("failed to load config: %w", err)
	}

	host, port, err := net.SplitHostPort(cfg.ListenAddr)
	if err != nil {
		return "", fmt.Errorf("invalid listen_addr %q: %w", cfg.ListenAddr, err)
	}
	if host == "" || host == "0.0.0.0" || host == "::" {
		host = "127.0.0.1"
	}
	return net.JoinHostPort(host, port), nil
}

func runHealthcheck(ctx context.Context, configPath string) error {
	target, err := healthcheckTargetAddr(ctx, configPath, os.LookupEnv)
	if err != nil {
		return fmt.Errorf("datasvc healthcheck: %w", err)
	}
	dialer := &net.Dialer{Timeout: 2 * time.Second}
	conn, err := dialer.DialContext(ctx, "tcp", target)
	if err != nil {
		return fmt.Errorf("datasvc healthcheck failed dialing %s: %w", target, err)
	}
	_ = conn.Close()
	return nil
}
