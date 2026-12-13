package main

import (
	"context"
	"errors"
	"io"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"
	"time"
)

func setupSyntheticRelease(t *testing.T, relName string, runtimeConfig bool) (string, string) {
	t.Helper()
	root := t.TempDir()
	mustMkdirAll(t, filepath.Join(root, "bin"))
	mustMkdirAll(t, filepath.Join(root, "releases", "0.1.0"))
	mustMkdirAll(t, filepath.Join(root, "erts-17.1.2", "bin"))
	mustMkdirAll(t, filepath.Join(root, "lib", "serviceradar_core-0.1.0", "priv"))

	exePath := filepath.Join(root, "bin", relName)
	mustWriteFile(t, exePath, "placeholder", 0o755)
	mustWriteFile(t, filepath.Join(root, "releases", "start_erl.data"), "17.1.2 0.1.0\n", 0o644)
	mustWriteFile(t, filepath.Join(root, "releases", "COOKIE"), "release-default-cookie\n", 0o600)

	sysBody := "[] .\n"
	if runtimeConfig {
		sysBody = "%% RUNTIME_CONFIG=true\n[] .\n"
	}
	mustWriteFile(t, filepath.Join(root, "releases", "0.1.0", "sys.config"), sysBody, 0o644)
	mustWriteFile(t, filepath.Join(root, "releases", "0.1.0", "vm.args"), "+A 4\n", 0o644)
	mustWriteFile(t, filepath.Join(root, "releases", "0.1.0", "remote.vm.args"), "\n", 0o644)
	mustWriteFile(t, filepath.Join(root, "lib", "serviceradar_core-0.1.0", "priv", "managed_ssl_dist.config"), "[{server, []}].\n", 0o644)

	return root, exePath
}

func mustMkdirAll(t *testing.T, path string) {
	t.Helper()
	if err := os.MkdirAll(path, 0o755); err != nil {
		t.Fatal(err)
	}
}

func mustWriteFile(t *testing.T, path, content string, mode os.FileMode) {
	t.Helper()
	if err := os.WriteFile(path, []byte(content), mode); err != nil {
		t.Fatal(err)
	}
}

func envLookupFromSlice(environ []string) envMap {
	return newEnvMap(environ)
}

func fixedHex() (string, error) {
	return "abcd", nil
}

func fixedHost() (string, error) {
	return "pod-0.test.local", nil
}

func TestCoreELXStartAndRuntimeConfigCopy(t *testing.T) {
	t.Parallel()

	root, exe := setupSyntheticRelease(t, appCoreELX, true)
	certDir := filepath.Join(root, "certs")
	mustMkdirAll(t, certDir)
	sslConf := filepath.Join(certDir, "ssl_dist.conf")
	mustWriteFile(t, sslConf, "[{server, []}].\n", 0o644)
	mustWriteFile(t, filepath.Join(certDir, "erlang_cookie"), "cluster-cookie\n", 0o600)
	tmpDir := filepath.Join(root, "tmp")

	spec, err := buildLaunchSpec(
		exe,
		[]string{exe, "start"},
		[]string{
			"SPIFFE_CERT_DIR=" + certDir,
			"RELEASE_TMP=" + tmpDir,
			"ELIXIR_ERL_OPTIONS=+fnu",
			"DEBUG_DIST=true",
		},
		time.Date(2026, 12, 12, 10, 20, 30, 0, time.UTC),
		fixedHex,
		fixedHost,
		io.Discard,
	)
	if err != nil {
		t.Fatalf("buildLaunchSpec failed: %v", err)
	}

	resolvedRoot, _ := filepath.EvalSymlinks(root)
	wantExec := filepath.Join(resolvedRoot, "erts-17.1.2", "bin", "erlexec")
	if spec.execPath != wantExec {
		t.Fatalf("execPath = %q, want %q", spec.execPath, wantExec)
	}
	if !spec.startEpmd {
		t.Fatal("expected distributed core_elx start to request epmd startup")
	}

	env := envLookupFromSlice(spec.env)
	if env["RELEASE_NODE"] != "serviceradar_core@pod-0.test.local" {
		t.Fatalf("RELEASE_NODE = %q", env["RELEASE_NODE"])
	}
	if env["RELEASE_COOKIE"] != "cluster-cookie" {
		t.Fatalf("RELEASE_COOKIE = %q", env["RELEASE_COOKIE"])
	}
	if !strings.Contains(env["ERL_FLAGS"], "-proto_dist inet_tls -ssl_dist_optfile "+sslConf) {
		t.Fatalf("ERL_FLAGS missing TLS dist flags: %q", env["ERL_FLAGS"])
	}
	if !strings.Contains(env["ERL_FLAGS"], "-kernel inet_dist_listen_min 9100 -kernel inet_dist_listen_max 9155") {
		t.Fatalf("ERL_FLAGS missing DEBUG_DIST flags: %q", env["ERL_FLAGS"])
	}
	if !strings.HasPrefix(env["PATH"], filepath.Join(resolvedRoot, "erts-17.1.2", "bin")+":") {
		t.Fatalf("PATH must include ERTS bin for epmd: %q", env["PATH"])
	}

	wantSysBase := filepath.Join(tmpDir, "serviceradar_core_elx-0.1.0-20261212102030-abcd.runtime")
	if env["RELEASE_SYS_CONFIG"] != wantSysBase {
		t.Fatalf("RELEASE_SYS_CONFIG = %q, want %q", env["RELEASE_SYS_CONFIG"], wantSysBase)
	}
	if _, err := os.Stat(wantSysBase + ".config"); err != nil {
		t.Fatalf("expected runtime sys.config copy at %s.config: %v", wantSysBase, err)
	}

	wantArgv := []string{
		wantExec,
		"-noshell",
		"+fnu",
		"-s", "elixir", "start_cli",
		"-mode", "embedded",
		"-setcookie", "cluster-cookie",
		"-start_epmd", "false",
		"-name", "serviceradar_core@pod-0.test.local",
		"-config", wantSysBase,
		"-boot", filepath.Join(resolvedRoot, "releases", "0.1.0", "start"),
		"-boot_var", "RELEASE_LIB", filepath.Join(resolvedRoot, "lib"),
		"-args_file", filepath.Join(resolvedRoot, "releases", "0.1.0", "vm.args"),
		"-extra", "--no-halt",
	}
	if !slices.Equal(spec.argv, wantArgv) {
		t.Fatalf("argv mismatch:\n got: %q\nwant: %q", spec.argv, wantArgv)
	}
}

func TestWebNGManagedCertPolicyAndCookie(t *testing.T) {
	t.Parallel()

	root, exe := setupSyntheticRelease(t, appWebNG, false)
	cookieFile := filepath.Join(root, "cookie.txt")
	mustWriteFile(t, cookieFile, "web-cookie\n", 0o600)

	// Incomplete managed policy must fail loudly.
	_, err := buildLaunchSpec(
		exe,
		[]string{exe, "start"},
		[]string{"SERVICERADAR_CERT_POLICY_URL=https://control.test/policy"},
		time.Now(),
		fixedHex,
		fixedHost,
		io.Discard,
	)
	if !errors.Is(err, errManagedPolicyIncomplete) {
		t.Fatalf("expected errManagedPolicyIncomplete, got %v", err)
	}

	spec, err := buildLaunchSpec(
		exe,
		[]string{exe, "start"},
		[]string{
			"HOSTNAME=web-0",
			"RELEASE_COOKIE_FILE=" + cookieFile,
			"SERVICERADAR_CERT_POLICY_URL=https://control.test/policy",
			"SERVICERADAR_CERT_POLICY_KEY_FILE=/etc/serviceradar/key.pub",
		},
		time.Now(),
		fixedHex,
		fixedHost,
		io.Discard,
	)
	if err != nil {
		t.Fatalf("managed policy buildLaunchSpec failed: %v", err)
	}
	env := envLookupFromSlice(spec.env)
	if env["RELEASE_NODE"] != "serviceradar_web_ng@web-0" {
		t.Fatalf("RELEASE_NODE = %q", env["RELEASE_NODE"])
	}
	if env["RELEASE_COOKIE"] != "web-cookie" {
		t.Fatalf("RELEASE_COOKIE = %q", env["RELEASE_COOKIE"])
	}
	if !strings.Contains(env["ERL_FLAGS"], "managed_ssl_dist.config") || !strings.Contains(env["ERL_FLAGS"], "+zdbbl 32768") {
		t.Fatalf("unexpected ERL_FLAGS: %q", env["ERL_FLAGS"])
	}
}

func TestNVRForcesNoDistributionAndEvalPassesExtraArgs(t *testing.T) {
	t.Parallel()

	_, exe := setupSyntheticRelease(t, appNVR, false)

	startSpec, err := buildLaunchSpec(
		exe,
		[]string{exe, "start"},
		[]string{"RELEASE_DISTRIBUTION=name"},
		time.Now(),
		fixedHex,
		fixedHost,
		io.Discard,
	)
	if err != nil {
		t.Fatalf("nvr start failed: %v", err)
	}
	if startSpec.startEpmd {
		t.Fatal("nvr must not start epmd when RELEASE_DISTRIBUTION=none")
	}
	if slices.Contains(startSpec.argv, "-name") || slices.Contains(startSpec.argv, "-sname") {
		t.Fatalf("nvr start argv must not contain distribution flags: %q", startSpec.argv)
	}

	evalSpec, err := buildLaunchSpec(
		exe,
		[]string{exe, "eval", "IO.puts(:ok)", "arg1"},
		nil,
		time.Now(),
		fixedHex,
		fixedHost,
		io.Discard,
	)
	if err != nil {
		t.Fatalf("nvr eval failed: %v", err)
	}
	if evalSpec.startEpmd {
		t.Fatal("eval must not start epmd")
	}
	tail := evalSpec.argv[len(evalSpec.argv)-5:]
	wantTail := []string{"-extra", "--eval", "IO.puts(:ok)", "--", "arg1"}
	if !slices.Equal(tail, wantTail) {
		t.Fatalf("eval tail = %q, want %q", tail, wantTail)
	}
}

func TestPidRequireFileAndRemote(t *testing.T) {
	t.Parallel()

	root, exe := setupSyntheticRelease(t, appAgentGateway, false)
	marker := filepath.Join(root, "migrations-complete")

	_, err := buildLaunchSpec(
		exe,
		[]string{exe, "pid", "--require-file", marker},
		[]string{"ENABLE_TLS_DIST=false"},
		time.Now(),
		fixedHex,
		fixedHost,
		io.Discard,
	)
	if !errors.Is(err, errRequiredFileAbsent) {
		t.Fatalf("expected errRequiredFileAbsent when marker missing, got %v", err)
	}

	mustWriteFile(t, marker, "done\n", 0o644)
	pidSpec, err := buildLaunchSpec(
		exe,
		[]string{exe, "pid", "--require-file", marker},
		[]string{"ENABLE_TLS_DIST=false"},
		time.Now(),
		fixedHex,
		fixedHost,
		io.Discard,
	)
	if err != nil {
		t.Fatalf("pid with present marker failed: %v", err)
	}
	if !slices.Contains(pidSpec.argv, "--rpc-eval") || !slices.Contains(pidSpec.argv, "IO.puts System.pid()") {
		t.Fatalf("unexpected pid argv: %q", pidSpec.argv)
	}

	remoteSpec, err := buildLaunchSpec(
		exe,
		[]string{exe, "remote"},
		[]string{"ENABLE_TLS_DIST=false"},
		time.Now(),
		fixedHex,
		fixedHost,
		io.Discard,
	)
	if err != nil {
		t.Fatalf("remote failed: %v", err)
	}
	if !slices.Contains(remoteSpec.argv, "-user") || !slices.Contains(remoteSpec.argv, "+iex") || !slices.Contains(remoteSpec.argv, "--remsh") {
		t.Fatalf("unexpected remote argv: %q", remoteSpec.argv)
	}
}

func TestExplicitTLSDistRejectsMissingOptfile(t *testing.T) {
	t.Parallel()

	root, exe := setupSyntheticRelease(t, appCoreELX, false)
	missing := filepath.Join(root, "does-not-exist.conf")

	_, err := buildLaunchSpec(
		exe,
		[]string{exe, "start"},
		[]string{"ENABLE_TLS_DIST=true", "SSL_DIST_OPTFILE=" + missing},
		time.Now(),
		fixedHex,
		fixedHost,
		io.Discard,
	)
	if !errors.Is(err, errInvalidSSLDistOptfile) {
		t.Fatalf("expected errInvalidSSLDistOptfile, got %v", err)
	}
}

func TestCustomReleaseNameKeepsServicePolicy(t *testing.T) {
	t.Parallel()

	for _, service := range []string{appWebNG, appCoreELX, appAgentGateway} {
		_, exe := setupSyntheticRelease(t, service, false)
		_, err := buildLaunchSpec(
			exe,
			[]string{exe, "start"},
			[]string{"RELEASE_NAME=custom", "SERVICERADAR_CERT_POLICY_URL=https://control.test/policy"},
			time.Now(),
			fixedHex,
			fixedHost,
			io.Discard,
		)
		if !errors.Is(err, errManagedPolicyIncomplete) {
			t.Errorf("%s: expected errManagedPolicyIncomplete, got %v", service, err)
		}
	}

	_, exe := setupSyntheticRelease(t, appNVR, false)
	spec, err := buildLaunchSpec(
		exe,
		[]string{exe, "start"},
		[]string{"RELEASE_NAME=custom"},
		time.Now(),
		fixedHex,
		fixedHost,
		io.Discard,
	)
	if err != nil {
		t.Fatalf("nvr start failed: %v", err)
	}
	if spec.startEpmd {
		t.Error("nvr must not enable distribution when RELEASE_NAME is overridden")
	}
	if got := envLookupFromSlice(spec.env)["RELEASE_NAME"]; got != "custom" {
		t.Errorf("RELEASE_NAME = %q, want custom", got)
	}
}

func TestRunReportsMissingEpmd(t *testing.T) {
	t.Parallel()

	_, exe := setupSyntheticRelease(t, appCoreELX, false)
	err := run(exe, []string{exe, "start"}, []string{"HOSTNAME=core-0", "ENABLE_TLS_DIST=false"}, io.Discard)
	if !errors.Is(err, os.ErrNotExist) || !strings.Contains(err.Error(), "epmd") {
		t.Fatalf("expected missing epmd error, got %v", err)
	}
}

func TestClusterNodesUseCanonicalHostname(t *testing.T) {
	t.Parallel()

	shortHost := func() (string, error) { return "node1", nil }
	lookups := []struct {
		name   string
		lookup func(context.Context, string) (string, error)
		want   string
	}{
		{
			name:   "canonical name",
			lookup: func(_ context.Context, host string) (string, error) { return host + ".example.test.", nil },
			want:   "node1.example.test",
		},
		{
			name:   "unresolvable host",
			lookup: func(context.Context, string) (string, error) { return "", os.ErrNotExist },
			want:   "node1",
		},
	}
	for service, node := range map[string]string{
		appCoreELX:      "serviceradar_core",
		appAgentGateway: "serviceradar_agent_gateway",
	} {
		for _, tc := range lookups {
			_, exe := setupSyntheticRelease(t, service, false)
			spec, err := buildLaunchSpec(
				exe,
				[]string{exe, "start"},
				[]string{"ENABLE_TLS_DIST=false"},
				time.Now(),
				fixedHex,
				func() (string, error) { return canonicalHostname(shortHost, tc.lookup) },
				io.Discard,
			)
			if err != nil {
				t.Fatalf("%s %s: %v", service, tc.name, err)
			}
			if got, want := envLookupFromSlice(spec.env)["RELEASE_NODE"], node+"@"+tc.want; got != want {
				t.Errorf("%s %s: RELEASE_NODE = %q, want %q", service, tc.name, got, want)
			}
		}
	}
}

func TestWebNGReportsTLSDistributionConfig(t *testing.T) {
	t.Parallel()

	root, exe := setupSyntheticRelease(t, appWebNG, false)
	resolvedRoot, err := filepath.EvalSymlinks(root)
	if err != nil {
		t.Fatal(err)
	}
	optFile := filepath.Join(root, "ssl_dist.conf")
	mustWriteFile(t, optFile, "[{server, []}].\n", 0o644)
	managedOptFile := filepath.Join(resolvedRoot, "lib", "serviceradar_core-0.1.0", "priv", "managed_ssl_dist.config")

	tests := []struct {
		name    string
		environ []string
		want    string
	}{
		{name: "TLS disabled"},
		{
			name:    "configured options file",
			environ: []string{"CLUSTER_TLS_ENABLED=true", "SSL_DIST_OPTFILE=" + optFile},
			want:    "TLS distribution enabled with config: " + optFile + "\n",
		},
		{
			name: "managed peer policy",
			environ: []string{
				"SERVICERADAR_CERT_POLICY_URL=https://control.test/policy",
				"SERVICERADAR_CERT_POLICY_KEY_FILE=/etc/serviceradar/key.pub",
			},
			want: "TLS distribution enabled with config: " + managedOptFile + "\n",
		},
	}
	for _, tc := range tests {
		var stdout strings.Builder
		if _, err := buildLaunchSpec(exe, []string{exe, "start"}, tc.environ, time.Now(), fixedHex, fixedHost, &stdout); err != nil {
			t.Fatalf("%s: %v", tc.name, err)
		}
		if stdout.String() != tc.want {
			t.Errorf("%s: stdout = %q, want %q", tc.name, stdout.String(), tc.want)
		}
	}
}
