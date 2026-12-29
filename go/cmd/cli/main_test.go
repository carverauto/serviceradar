package main

import (
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"strings"
	"testing"

	"github.com/BurntSushi/toml"
)

func srctlBinary(t *testing.T) string {
	t.Helper()
	binary := os.Getenv("SRCTL_BINARY")
	if binary == "" {
		binary = filepath.Join(t.TempDir(), "srctl")
		if output, err := exec.CommandContext(t.Context(), "go", "build", "-o", binary, ".").CombinedOutput(); err != nil {
			t.Fatalf("building srctl: %v: %s", err, output)
		}
	} else {
		binary = filepath.Join(os.Getenv("TEST_SRCDIR"), os.Getenv("TEST_WORKSPACE"), binary)
	}

	return binary
}

func TestAnsibleCompanion(t *testing.T) {
	binary := srctlBinary(t)
	dir := t.TempDir()
	t.Setenv("PATH", dir)

	run := func(code int, message string) {
		t.Helper()

		cmd := exec.CommandContext(t.Context(), binary, "ansible", "launch")
		output, err := cmd.CombinedOutput()
		if cmd.ProcessState == nil || cmd.ProcessState.ExitCode() != code || !strings.Contains(string(output), message) {
			t.Fatalf("expected status %d and %q, got %v with %q", code, message, err, output)
		}
		if code != 1 && strings.Contains(string(output), "PATH") {
			t.Fatalf("unexpected installation advice: %s", output)
		}
	}

	run(1, "serviceradar-cli on PATH")

	companion := filepath.Join(dir, "serviceradar-cli")
	script := "#!/bin/sh\necho 'stale confirmation' >&2\nexit 23\n"
	if err := os.WriteFile(companion, []byte(script), 0o700); err != nil {
		t.Fatal(err)
	}

	run(23, "stale confirmation")

	aliasDir := t.TempDir()
	if err := os.Symlink(binary, filepath.Join(aliasDir, "serviceradar-cli")); err != nil {
		t.Fatal(err)
	}

	t.Setenv("PATH", aliasDir+string(os.PathListSeparator)+dir)
	run(1, "install @carverauto/serviceradar-cli")
}

func TestEnrollCollectorBundle(t *testing.T) {
	binary := srctlBinary(t)
	t.Setenv("SERVICERADAR_ONBOARDING_TOKEN_PUBLIC_KEY", "")
	source, dest := t.TempDir(), t.TempDir()
	config := filepath.Join(dest, "config")
	certs := filepath.Join(dest, "certificates")
	creds := filepath.Join(dest, "credentials")

	for name, content := range map[string]string{
		"config/otel.toml": "[nats]\ncreds_file = \"/etc/serviceradar/creds/nats-collector.creds\"\n",
		"config/log-collector.toml": `[flowgger]
enabled = false
[otel]
enabled = true
config_file = "/etc/serviceradar/otel.toml"
[rules.nats]
creds_file = "/etc/serviceradar/creds/nats-collector.creds"
`,
		"creds/nats.creds":        "synthetic-collector-credentials",
		"certs/collector.pem":     "synthetic-certificate",
		"certs/collector-key.pem": "synthetic-key",
		"certs/ca-chain.pem":      "synthetic-ca",
	} {
		path := filepath.Join(source, name)
		if err := os.MkdirAll(filepath.Dir(path), 0o700); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(path, []byte(content), 0o600); err != nil {
			t.Fatal(err)
		}
	}

	// An offline install must work even when the Core TLS CA is unavailable.
	args := []string{"enroll", "--collector-bundle", source, "--config-dir", config,
		"--cert-dir", certs, "--creds-dir", creds, "--ca-file", filepath.Join(dest, "missing.pem")}
	run := func(code int, message string, flags ...string) {
		t.Helper()
		cmd := exec.CommandContext(t.Context(), binary, slices.Concat(args, flags)...)
		output, err := cmd.CombinedOutput()
		if cmd.ProcessState == nil || cmd.ProcessState.ExitCode() != code || !strings.Contains(string(output), message) {
			t.Fatalf("enroll %v expected status %d and %q, got %v with %q", flags, code, message, err, output)
		}
	}

	run(1, "requires --config-file")
	run(1, "exactly one", "--token", "edgepkg-v3:synthetic", "--config-file", "otel.toml")
	if entries, err := os.ReadDir(dest); err != nil || len(entries) != 0 {
		t.Fatalf("invalid enrollment touched destination: %v, %v", entries, err)
	}

	run(0, "", "--config-file", "otel.toml")
	read := func(path string) string {
		t.Helper()
		data, err := os.ReadFile(path)
		if err != nil {
			t.Fatal(err)
		}
		return string(data)
	}

	installedCreds := filepath.Join(creds, "nats-collector.creds")
	type natsSettings struct {
		CredsFile string `toml:"creds_file"`
	}
	var otel struct{ NATS natsSettings }
	var launcher struct {
		OTEL struct {
			Enabled    bool
			ConfigFile string `toml:"config_file"`
		}
		Rules struct{ NATS natsSettings }
	}
	if _, err := toml.DecodeFile(filepath.Join(config, "otel.toml"), &otel); err != nil {
		t.Fatal(err)
	}
	if _, err := toml.DecodeFile(filepath.Join(config, "log-collector.toml"), &launcher); err != nil {
		t.Fatal(err)
	}
	if !launcher.OTEL.Enabled || launcher.OTEL.ConfigFile != filepath.Join(config, "otel.toml") {
		t.Fatalf("launcher does not select the installed OTEL config: %+v", launcher.OTEL)
	}
	if otel.NATS.CredsFile != installedCreds || launcher.Rules.NATS.CredsFile != installedCreds {
		t.Fatalf("collector and launcher must reference %q, got %q and %q", installedCreds, otel.NATS.CredsFile, launcher.Rules.NATS.CredsFile)
	}
	if read(installedCreds) != "synthetic-collector-credentials" || read(filepath.Join(certs, "collector-key.pem")) != "synthetic-key" {
		t.Fatal("missing or incorrect collector identity")
	}

	if err := os.WriteFile(installedCreds, []byte("local-customization"), 0o600); err != nil {
		t.Fatal(err)
	}
	run(1, "--force", "--config-file", "otel.toml")
	if read(installedCreds) != "local-customization" {
		t.Fatal("replaced local credentials without --force")
	}
	run(0, "", "--config-file", "otel.toml", "--force")
	if read(installedCreds) != "synthetic-collector-credentials" {
		t.Fatal("--force did not replace the installed credentials")
	}

	agentDir := t.TempDir()
	agentConfig := filepath.Join(agentDir, "agent.json")
	if err := os.WriteFile(agentConfig, []byte(`{"agent_id":"existing"}`), 0o600); err != nil {
		t.Fatal(err)
	}
	cmd := exec.CommandContext(t.Context(), binary, "enroll", "--force",
		"--token", "edgepkg-v3:synthetic",
		"--config-file", "otel.toml",
		"--config", agentConfig,
		"--cert-dir", filepath.Join(agentDir, "certs"),
		"--ca-file", filepath.Join(agentDir, "missing.pem"),
	)
	output, err := cmd.CombinedOutput()
	if cmd.ProcessState == nil || cmd.ProcessState.ExitCode() != 1 || !strings.Contains(string(output), "collector enrollment token") {
		t.Fatalf("expected agent token rejection with --config-file, got %v with %q", err, output)
	}
	if read(agentConfig) != `{"agent_id":"existing"}` {
		t.Fatal("rejected agent token modified existing agent config")
	}
}

// Sysmon target queries contain quotes and spaces. Keep the exact argv and
// propagate a permission failure to automation calling the Go launcher.
func TestSysmonProfileCompanion(t *testing.T) {
	binary := srctlBinary(t)
	dir := t.TempDir()
	t.Setenv("PATH", dir)
	script := "#!/bin/sh\nprintf '%s\\n' \"$@\"\nexit 17\n"
	if err := os.WriteFile(filepath.Join(dir, "serviceradar-cli"), []byte(script), 0o700); err != nil {
		t.Fatal(err)
	}

	args := []string{"sysmon", "profile", "preview", "--instance", "https://monitor.example.org",
		"--target-query", `in:devices hostname:"host.example.org"`, "--json"}
	cmd := exec.CommandContext(t.Context(), binary, args...)
	output, err := cmd.CombinedOutput()
	if cmd.ProcessState == nil || cmd.ProcessState.ExitCode() != 17 || string(output) != strings.Join(args, "\n")+"\n" {
		t.Fatalf("expected companion status 17 with original arguments, got %v with %q", err, output)
	}
}
