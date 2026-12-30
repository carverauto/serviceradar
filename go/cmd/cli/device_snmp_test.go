package main

import (
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
)

func TestDeviceSNMPCompanion(t *testing.T) {
	binary := srctlBinary(t)
	dir := t.TempDir()
	t.Setenv("PATH", dir)

	script := "#!/bin/sh\nprintf '%s\\n' \"$@\"\n"
	if err := os.WriteFile(filepath.Join(dir, "serviceradar-cli"), []byte(script), 0o700); err != nil {
		t.Fatal(err)
	}

	args := []string{"devices", "snmp", "--uid", "sr:example", "--instance", "https://monitor.example.org", "--page", "3", "--json"}
	output, err := exec.CommandContext(t.Context(), binary, args...).CombinedOutput()
	if err != nil || string(output) != strings.Join(args, "\n")+"\n" {
		t.Fatalf("srctl devices snmp lost companion flags or output: %v (%s)", err, output)
	}
}
