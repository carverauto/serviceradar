package main

import (
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
)

func TestAnsibleCompanion(t *testing.T) {
	binary := os.Getenv("SRCTL_BINARY")
	if binary == "" {
		binary = filepath.Join(t.TempDir(), "srctl")
		if output, err := exec.CommandContext(t.Context(), "go", "build", "-o", binary, ".").CombinedOutput(); err != nil {
			t.Fatalf("building srctl: %v: %s", err, output)
		}
	} else {
		binary = filepath.Join(os.Getenv("TEST_SRCDIR"), os.Getenv("TEST_WORKSPACE"), binary)
	}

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
