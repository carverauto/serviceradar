package agent

import (
	"os"
	"path/filepath"
	"runtime"
	"strings"
)

// Default configuration and state roots. Windows keeps both under ProgramData,
// which survives upgrades and is writable by the service account; every other
// platform keeps the historical unix layout.
const (
	unixConfigDir             = "/etc/serviceradar"
	unixStateDir              = "/var/lib/serviceradar"
	unixLogDir                = "/var/log/serviceradar"
	windowsDefaultProgramData = `C:\ProgramData`
	goosWindows               = "windows"
)

// DefaultConfigPath is the agent config file used when --config is not given.
func DefaultConfigPath() string {
	return filepath.Join(defaultConfigDir(), "agent.json")
}

// DefaultEdgeRecordSpoolDir is the edge-record spool directory used when the
// config names none: <state dir>/agent/edge-records, which is
// /var/lib/serviceradar/agent/edge-records outside Windows. The packages, the
// chart and Docker Compose provide the agent runtime directory it lives in.
func DefaultEdgeRecordSpoolDir() string {
	return filepath.Join(defaultStateDir(), "agent", "edge-records")
}

// DefaultLogDir is where the agent writes its log file when it runs without a
// console (as a Windows service).
func DefaultLogDir() string {
	return logDirFor(runtime.GOOS, os.Getenv)
}

func defaultConfigDir() string {
	return configDirFor(runtime.GOOS, os.Getenv)
}

func defaultStateDir() string {
	return stateDirFor(runtime.GOOS, os.Getenv)
}

func configDirFor(goos string, getenv func(string) string) string {
	if goos == goosWindows {
		return windowsServiceRadarDir(getenv, "config")
	}

	return unixConfigDir
}

func stateDirFor(goos string, getenv func(string) string) string {
	if goos == goosWindows {
		return windowsServiceRadarDir(getenv, "data")
	}

	return unixStateDir
}

func logDirFor(goos string, getenv func(string) string) string {
	if goos == goosWindows {
		return windowsServiceRadarDir(getenv, "logs")
	}

	return unixLogDir
}

// releaseRuntimeRootFor is the agent runtime root used when none is configured. On
// Windows it is inside the data directory that go/pkg/winacl restricts, because
// the service runs the add-ons staged there as SYSTEM. addonDir in that package
// must match it.
func releaseRuntimeRootFor(goos string, getenv func(string) string) string {
	if goos == goosWindows {
		return stateDirFor(goos, getenv) + `\agent`
	}

	return defaultReleaseRuntimeRoot
}

// windowsServiceRadarDir builds the path with explicit backslashes so it is the
// same whichever platform computes it.
func windowsServiceRadarDir(getenv func(string) string, leaf string) string {
	root := strings.TrimRight(strings.TrimSpace(getenv("ProgramData")), `\/`)
	if root == "" {
		root = windowsDefaultProgramData
	}

	return root + `\ServiceRadar\` + leaf
}
