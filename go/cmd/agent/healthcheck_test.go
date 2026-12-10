package main

import (
	"os"
	"path/filepath"
	"testing"

	"github.com/stretchr/testify/require"
)

func TestCheckLiveAgentProcess(t *testing.T) {
	t.Parallel()

	procRoot := t.TempDir()

	writeProc := func(pid, cmdline, stat string) {
		t.Helper()
		dir := filepath.Join(procRoot, pid)
		require.NoError(t, os.MkdirAll(dir, 0o755))
		require.NoError(t, os.WriteFile(filepath.Join(dir, "cmdline"), []byte(cmdline), 0o600))
		if stat != "" {
			require.NoError(t, os.WriteFile(filepath.Join(dir, "stat"), []byte(stat), 0o600))
		}
	}

	// Self PID is ignored.
	writeProc("42", "/usr/local/lib/serviceradar/agent/serviceradar-agent-seed\x00-config\x00/etc/serviceradar/agent.json\x00", "42 (serviceradar-ag) S 1 1 1")
	require.ErrorIs(t, checkLiveAgentProcess(procRoot, 42), errNoLiveAgentProcess)

	// Healthcheck and zombie processes are ignored.
	writeProc("99", "/usr/local/lib/serviceradar/agent/serviceradar-agent-seed\x00-healthcheck\x00", "99 (serviceradar-ag) S 1 1 1")
	writeProc("100", "/usr/local/lib/serviceradar/agent/serviceradar-agent-seed\x00-config\x00/etc/serviceradar/agent.json\x00", "100 (serviceradar-ag) Z 1 1 1")
	require.ErrorIs(t, checkLiveAgentProcess(procRoot, 42), errNoLiveAgentProcess)

	// Live sibling agent process satisfies the healthcheck.
	writeProc("101", "/usr/local/lib/serviceradar/agent/serviceradar-agent-seed\x00-config\x00/etc/serviceradar/agent.json\x00", "101 (serviceradar-ag) S 1 1 1")
	require.NoError(t, checkLiveAgentProcess(procRoot, 42))
}
