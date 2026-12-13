package main

import (
	"bytes"
	"context"
	"crypto/rand"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"syscall"
	"time"
)

const (
	distSname       = "sname"
	epmdStartWait   = 5 * time.Second
	runtimeMarker   = "RUNTIME_CONFIG=true"
	defaultPathDirs = "/app/bin:/usr/local/bin:/usr/bin:/bin"
)

var (
	errMissingCommand     = errors.New("missing release command (expected start, start_iex, eval, rpc, pid, remote, restart, stop, or version)")
	errUnknownCommand     = errors.New("unknown release command")
	errMissingExpr        = errors.New("command requires an Elixir expression argument")
	errInvalidDist        = errors.New("expected RELEASE_DISTRIBUTION to be sname, name, or none")
	errInvalidStartErl    = errors.New("invalid releases/start_erl.data")
	errRequiredFileAbsent = errors.New("required file does not exist")
	errInvalidPidArgs     = errors.New("pid accepts at most --require-file <path>")
)

type launchSpec struct {
	execPath  string
	argv      []string
	env       []string
	startEpmd bool
	epmdPath  string
	output    string
}

type releaseLayout struct {
	root        string
	name        string
	prog        string
	ertsVsn     string
	relVsn      string
	relVsnDir   string
	binDir      string
	erlexecPath string
	epmdPath    string
}

func readStartErlData(releaseRoot string) (string, string, error) {
	path := filepath.Join(releaseRoot, "releases", "start_erl.data")
	raw, err := os.ReadFile(path)
	if err != nil {
		return "", "", fmt.Errorf("read %s: %w", path, err)
	}
	fields := strings.Fields(string(raw))
	if len(fields) < 2 {
		return "", "", fmt.Errorf("%w: %q", errInvalidStartErl, string(raw))
	}
	return fields[0], fields[1], nil
}

func randomHex2() (string, error) {
	var buf [2]byte
	if _, err := rand.Read(buf[:]); err != nil {
		return "", err
	}
	return hex.EncodeToString(buf[:]), nil
}

func ensurePathContains(e envMap, dir string) {
	current := e.get("PATH")
	if current == "" {
		e["PATH"] = dir + ":" + defaultPathDirs
		return
	}
	for _, entry := range filepath.SplitList(current) {
		if entry == dir {
			return
		}
	}
	e["PATH"] = dir + ":" + current
}

func exportReleaseSysConfig(e envMap, layout releaseLayout, now time.Time, randHex func() (string, error)) error {
	defaultSys := e.nonEmptyOr("RELEASE_SYS_CONFIG", filepath.Join(layout.relVsnDir, "sys"))
	srcPath := defaultSys + ".config"
	raw, err := os.ReadFile(srcPath)
	if err != nil {
		return fmt.Errorf("read sys config %s: %w", srcPath, err)
	}

	if !bytes.Contains(raw, []byte(runtimeMarker)) {
		e["RELEASE_SYS_CONFIG"] = defaultSys
		return nil
	}

	tmpDir := e["RELEASE_TMP"]
	if err := os.MkdirAll(tmpDir, 0o755); err != nil {
		return fmt.Errorf("create RELEASE_TMP %s: %w", tmpDir, err)
	}
	suffix, err := randHex()
	if err != nil {
		return fmt.Errorf("generate runtime config suffix: %w", err)
	}

	baseName := fmt.Sprintf("%s-%s-%s-%s.runtime", layout.name, layout.relVsn, now.UTC().Format("20060102150405"), suffix)
	destBase := filepath.Join(tmpDir, baseName)
	destPath := destBase + ".config"

	f, err := os.OpenFile(destPath, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0o600)
	if err != nil {
		return fmt.Errorf("cannot start release because it could not write %s: %w", destPath, err)
	}
	if _, err := f.Write(raw); err != nil {
		_ = f.Close()
		_ = os.Remove(destPath)
		return fmt.Errorf("write %s: %w", destPath, err)
	}
	if err := f.Close(); err != nil {
		_ = os.Remove(destPath)
		return fmt.Errorf("close %s: %w", destPath, err)
	}

	e["RELEASE_SYS_CONFIG"] = destBase
	return nil
}

func distributionArgs(dist, node string) ([]string, bool, error) {
	switch dist {
	case distNone:
		return nil, false, nil
	case distName, distSname:
		return []string{"-" + dist, node}, true, nil
	default:
		return nil, false, fmt.Errorf("%w: %q", errInvalidDist, dist)
	}
}

func parsePidRequireFile(args []string) (string, error) {
	if len(args) == 0 {
		return "", nil
	}
	if len(args) == 2 && args[0] == "--require-file" && args[1] != "" {
		return args[1], nil
	}
	if len(args) == 1 && strings.HasPrefix(args[0], "--require-file=") {
		val := strings.TrimPrefix(args[0], "--require-file=")
		if val != "" {
			return val, nil
		}
	}
	return "", errInvalidPidArgs
}

func buildLaunchSpec(
	exePath string,
	args []string,
	environ []string,
	now time.Time,
	randHex func() (string, error),
	hostnameFn func() (string, error),
) (launchSpec, error) {
	if len(args) < 2 || args[1] == "" {
		return launchSpec{}, errMissingCommand
	}

	resolvedExe, err := filepath.EvalSymlinks(exePath)
	if err != nil {
		return launchSpec{}, fmt.Errorf("resolve launcher path %s: %w", exePath, err)
	}
	releaseRoot := filepath.Dir(filepath.Dir(resolvedExe))
	ertsVsn, defaultRelVsn, err := readStartErlData(releaseRoot)
	if err != nil {
		return launchSpec{}, err
	}

	e := newEnvMap(environ)
	releaseName := e.nonEmptyOr("RELEASE_NAME", filepath.Base(resolvedExe))
	releaseVsn := e.nonEmptyOr("RELEASE_VSN", defaultRelVsn)
	command := args[1]
	releaseProg := e.nonEmptyOr("RELEASE_PROG", filepath.Base(args[0]))

	layout := releaseLayout{
		root:        releaseRoot,
		name:        releaseName,
		prog:        releaseProg,
		ertsVsn:     ertsVsn,
		relVsn:      releaseVsn,
		relVsnDir:   filepath.Join(releaseRoot, "releases", releaseVsn),
		binDir:      filepath.Join(releaseRoot, "erts-"+ertsVsn, "bin"),
		erlexecPath: filepath.Join(releaseRoot, "erts-"+ertsVsn, "bin", "erlexec"),
		epmdPath:    filepath.Join(releaseRoot, "erts-"+ertsVsn, "bin", "epmd"),
	}

	e["RELEASE_ROOT"] = layout.root
	e["RELEASE_NAME"] = layout.name
	e["RELEASE_VSN"] = layout.relVsn
	e["RELEASE_COMMAND"] = command
	e["RELEASE_PROG"] = layout.prog

	if command == "version" {
		return launchSpec{output: layout.name + " " + layout.relVsn + "\n"}, nil
	}

	if err := applyAppReleaseEnv(e, layout.name, layout.root, hostnameFn); err != nil {
		return launchSpec{}, err
	}

	if err := applyReleaseDefaults(e, layout); err != nil {
		return launchSpec{}, err
	}

	ensurePathContains(e, layout.binDir)
	e["EMU"] = "beam"
	e["ROOTDIR"] = e.nonEmptyOr("ERL_ROOTDIR", layout.root)
	e["BINDIR"] = layout.binDir
	e["PROGNAME"] = "erl"

	return buildCommandSpec(command, args[2:], e, layout, now, randHex)
}

func applyReleaseDefaults(e envMap, layout releaseLayout) error {
	if e.get("RELEASE_COOKIE") == "" {
		cookiePath := filepath.Join(layout.root, "releases", "COOKIE")
		cookie, err := readTrimmedFile(cookiePath)
		if err != nil {
			return fmt.Errorf("read default release cookie %s: %w", cookiePath, err)
		}
		e["RELEASE_COOKIE"] = cookie
	}
	e["RELEASE_MODE"] = e.nonEmptyOr("RELEASE_MODE", "embedded")
	e["RELEASE_NODE"] = e.nonEmptyOr("RELEASE_NODE", layout.name)
	e["RELEASE_TMP"] = e.nonEmptyOr("RELEASE_TMP", filepath.Join(layout.root, "tmp"))
	e["RELEASE_VM_ARGS"] = e.nonEmptyOr("RELEASE_VM_ARGS", filepath.Join(layout.relVsnDir, "vm.args"))
	e["RELEASE_REMOTE_VM_ARGS"] = e.nonEmptyOr("RELEASE_REMOTE_VM_ARGS", filepath.Join(layout.relVsnDir, "remote.vm.args"))
	e["RELEASE_DISTRIBUTION"] = e.nonEmptyOr("RELEASE_DISTRIBUTION", distSname)
	e["RELEASE_BOOT_SCRIPT"] = e.nonEmptyOr("RELEASE_BOOT_SCRIPT", "start")
	e["RELEASE_BOOT_SCRIPT_CLEAN"] = e.nonEmptyOr("RELEASE_BOOT_SCRIPT_CLEAN", "start_clean")
	return nil
}

func buildCommandSpec(
	command string,
	rest []string,
	e envMap,
	layout releaseLayout,
	now time.Time,
	randHex func() (string, error),
) (launchSpec, error) {
	switch command {
	case "start":
		return buildStartSpec(e, layout, now, randHex, false)
	case "start_iex":
		return buildStartSpec(e, layout, now, randHex, true)
	case "eval":
		if len(rest) == 0 || rest[0] == "" {
			return launchSpec{}, errMissingExpr
		}
		return buildEvalSpec(e, layout, now, randHex, rest[0], rest[1:])
	case "rpc":
		if len(rest) == 0 || rest[0] == "" {
			return launchSpec{}, errMissingExpr
		}
		return buildRPCSpec(e, layout, randHex, rest[0])
	case "pid":
		reqFile, err := parsePidRequireFile(rest)
		if err != nil {
			return launchSpec{}, err
		}
		if reqFile != "" && !isRegularFile(reqFile) {
			return launchSpec{}, fmt.Errorf("%w: %s", errRequiredFileAbsent, reqFile)
		}
		return buildRPCSpec(e, layout, randHex, "IO.puts System.pid()")
	case "restart", "stop":
		return buildRPCSpec(e, layout, randHex, "System."+command+"()")
	case "remote":
		return buildRemoteSpec(e, layout, randHex)
	default:
		return launchSpec{}, fmt.Errorf("%w: %q", errUnknownCommand, command)
	}
}

func baseErlPrefix(e envMap, layout releaseLayout, iexMode bool) []string {
	erlOpts := strings.Fields(e.get("ELIXIR_ERL_OPTIONS"))
	argv := make([]string, 0, 24+len(erlOpts))
	argv = append(argv, layout.erlexecPath, "-noshell")
	argv = append(argv, erlOpts...)
	if iexMode {
		argv = append(argv, "-user", "elixir")
	} else {
		argv = append(argv, "-s", "elixir", "start_cli")
	}
	return argv
}

func buildStartSpec(
	e envMap,
	layout releaseLayout,
	now time.Time,
	randHex func() (string, error),
	iexMode bool,
) (launchSpec, error) {
	if err := exportReleaseSysConfig(e, layout, now, randHex); err != nil {
		return launchSpec{}, err
	}
	distArgs, usesDist, err := distributionArgs(e["RELEASE_DISTRIBUTION"], e["RELEASE_NODE"])
	if err != nil {
		return launchSpec{}, err
	}

	argv := baseErlPrefix(e, layout, iexMode)
	argv = append(argv, "-mode", e["RELEASE_MODE"], "-setcookie", e["RELEASE_COOKIE"])
	argv = append(argv, distArgs...)
	argv = append(argv,
		"-config", e["RELEASE_SYS_CONFIG"],
		"-boot", filepath.Join(layout.relVsnDir, e["RELEASE_BOOT_SCRIPT"]),
		"-boot_var", "RELEASE_LIB", filepath.Join(layout.root, "lib"),
		"-args_file", e["RELEASE_VM_ARGS"],
		"-extra", "--no-halt",
	)
	if iexMode {
		argv = append(argv, "+iex")
	}

	return launchSpec{
		execPath:  layout.erlexecPath,
		argv:      argv,
		env:       e.toSlice(),
		startEpmd: usesDist,
		epmdPath:  layout.epmdPath,
	}, nil
}

func buildEvalSpec(
	e envMap,
	layout releaseLayout,
	now time.Time,
	randHex func() (string, error),
	expr string,
	extra []string,
) (launchSpec, error) {
	if err := exportReleaseSysConfig(e, layout, now, randHex); err != nil {
		return launchSpec{}, err
	}

	argv := baseErlPrefix(e, layout, false)
	argv = append(argv,
		"-setcookie", e["RELEASE_COOKIE"],
		"-config", e["RELEASE_SYS_CONFIG"],
		"-boot", filepath.Join(layout.relVsnDir, e["RELEASE_BOOT_SCRIPT_CLEAN"]),
		"-boot_var", "RELEASE_LIB", filepath.Join(layout.root, "lib"),
		"-args_file", e["RELEASE_VM_ARGS"],
		"-extra", "--eval", expr, "--",
	)
	argv = append(argv, extra...)

	return launchSpec{
		execPath: layout.erlexecPath,
		argv:     argv,
		env:      e.toSlice(),
	}, nil
}

func buildRPCSpec(
	e envMap,
	layout releaseLayout,
	randHex func() (string, error),
	expr string,
) (launchSpec, error) {
	suffix, err := randHex()
	if err != nil {
		return launchSpec{}, fmt.Errorf("generate rpc node suffix: %w", err)
	}
	distArgs, usesDist, err := distributionArgs(e["RELEASE_DISTRIBUTION"], fmt.Sprintf("rpc-%s-%s", suffix, e["RELEASE_NODE"]))
	if err != nil {
		return launchSpec{}, err
	}

	argv := baseErlPrefix(e, layout, false)
	argv = append(argv, "-hidden", "-setcookie", e["RELEASE_COOKIE"])
	argv = append(argv, distArgs...)
	argv = append(argv,
		"-boot", filepath.Join(layout.relVsnDir, e["RELEASE_BOOT_SCRIPT_CLEAN"]),
		"-boot_var", "RELEASE_LIB", filepath.Join(layout.root, "lib"),
		"-args_file", e["RELEASE_REMOTE_VM_ARGS"],
		"-extra", "--rpc-eval", e["RELEASE_NODE"], expr,
	)

	return launchSpec{
		execPath:  layout.erlexecPath,
		argv:      argv,
		env:       e.toSlice(),
		startEpmd: usesDist,
		epmdPath:  layout.epmdPath,
	}, nil
}

func buildRemoteSpec(
	e envMap,
	layout releaseLayout,
	randHex func() (string, error),
) (launchSpec, error) {
	suffix, err := randHex()
	if err != nil {
		return launchSpec{}, fmt.Errorf("generate remote node suffix: %w", err)
	}
	distArgs, usesDist, err := distributionArgs(e["RELEASE_DISTRIBUTION"], fmt.Sprintf("rem-%s-%s", suffix, e["RELEASE_NODE"]))
	if err != nil {
		return launchSpec{}, err
	}

	argv := baseErlPrefix(e, layout, true)
	argv = append(argv, "-hidden", "-setcookie", e["RELEASE_COOKIE"])
	argv = append(argv, distArgs...)
	argv = append(argv,
		"-boot", filepath.Join(layout.relVsnDir, e["RELEASE_BOOT_SCRIPT_CLEAN"]),
		"-boot_var", "RELEASE_LIB", filepath.Join(layout.root, "lib"),
		"-args_file", e["RELEASE_REMOTE_VM_ARGS"],
		"-extra", "--no-halt", "+iex", "--remsh", e["RELEASE_NODE"],
	)

	return launchSpec{
		execPath:  layout.erlexecPath,
		argv:      argv,
		env:       e.toSlice(),
		startEpmd: usesDist,
		epmdPath:  layout.epmdPath,
	}, nil
}

func startEpmdDaemon(epmdPath string, env []string) error {
	if !isRegularFile(epmdPath) {
		return nil
	}
	ctx, cancel := context.WithTimeout(context.Background(), epmdStartWait)
	defer cancel()
	cmd := exec.CommandContext(ctx, epmdPath, "-daemon")
	cmd.Env = env
	if output, err := cmd.CombinedOutput(); err != nil {
		return fmt.Errorf("start epmd daemon (%s): %w: %s", epmdPath, err, strings.TrimSpace(string(output)))
	}
	return nil
}

func run(exePath string, args, environ []string, stdout io.Writer) error {
	spec, err := buildLaunchSpec(exePath, args, environ, time.Now(), randomHex2, os.Hostname)
	if err != nil {
		return err
	}
	if spec.output != "" {
		_, err = io.WriteString(stdout, spec.output)
		return err
	}
	if spec.startEpmd {
		if err := startEpmdDaemon(spec.epmdPath, spec.env); err != nil {
			return err
		}
	}
	return syscall.Exec(spec.execPath, spec.argv, spec.env)
}

func main() {
	exePath, err := os.Executable()
	if err != nil {
		_, _ = fmt.Fprintf(os.Stderr, "elixir-release-launcher: resolve executable: %v\n", err)
		os.Exit(1)
	}
	if err := run(exePath, os.Args, os.Environ(), os.Stdout); err != nil {
		_, _ = fmt.Fprintf(os.Stderr, "elixir-release-launcher: %v\n", err)
		os.Exit(1)
	}
}
