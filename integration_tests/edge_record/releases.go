/*
 * Copyright 2026 Carver Automation Corporation.
 *
 * Licensed under the Apache License, Version 2.0 (the "License");
 * you may not use this file except in compliance with the License.
 * You may obtain a copy of the License at
 *
 *     http://www.apache.org/licenses/LICENSE-2.0
 *
 * Unless required by applicable law or agreed to in writing, software
 * distributed under the License is distributed on an "AS IS" BASIS,
 * WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
 * See the License for the specific language governing permissions and
 * limitations under the License.
 */

// Package verticalslice hosts the harness for
// //integration_tests/edge_record:vertical_slice_test (unify-sweep-results-proto
// task 0.12). This file manages the lifecycle of the two real Elixir Mix
// releases the harness starts as literal OS subprocesses -- mirroring how
// docker-compose.yml actually deploys serviceradar-agent-gateway and
// serviceradar-core-elx as separate services, rather than starting both
// OTP apps in one BEAM VM -- so the target satisfies task 0.12's "starts the
// production supervision and configuration" requirement literally.
package verticalslice

import (
	"archive/tar"
	"compress/gzip"
	"context"
	cryptorand "crypto/rand"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"time"
)

const (
	releaseStopTimeout        = 10 * time.Second
	releaseStopCommandTimeout = 5 * time.Second
	releaseCmdWaitDelay       = 2 * time.Second
)

var (
	errReleaseExited      = errors.New("verticalslice: release exited early")
	errReleaseUnhealthy   = errors.New("verticalslice: release did not become healthy")
	errReleaseBinNotFound = errors.New("verticalslice: release binary not found")
)

// ReleaseProcess is one running Elixir Mix release, started as a real
// `bin/<name> start` subprocess against a scratch environment.
type ReleaseProcess struct {
	Name      string
	NodeName  string
	Cookie    string
	HealthURL string
	RootDir   string // the extracted release directory (contains bin/<name>)

	cmd        *exec.Cmd
	exited     chan struct{}
	waitErr    error
	stdoutPath string
	stderrPath string
	secrets    []string
}

// ReleaseEnv is what StartRelease needs from a release's configuration: the
// environment to boot it with, and which of those values must never reach a
// log that leaves this test.
type ReleaseEnv interface {
	Env() map[string]string
	Secrets() []string
}

// ExtractRelease unpacks releaseTarPath into workDir/<releaseName> and returns
// the extracted directory path. Callers starting multiple releases can run
// ExtractRelease concurrently before launching the BEAM VMs.
func ExtractRelease(releaseTarPath, releaseName, workDir string) (string, error) {
	extractDir := filepath.Join(workDir, releaseName)
	if err := os.MkdirAll(extractDir, 0o755); err != nil {
		return "", fmt.Errorf("verticalslice: mkdir %s: %w", extractDir, err)
	}
	if err := extractTarGz(releaseTarPath, extractDir); err != nil {
		return "", fmt.Errorf("verticalslice: extract %s: %w", releaseTarPath, err)
	}
	return extractDir, nil
}

// StartRelease extracts releaseTarPath (a gzipped tar produced by Bazel's
// elixir_release rule) into workDir/<releaseName>, then execs
// "<extracted>/bin/<releaseName> start" as a background process with env
// merged from a minimal host passthrough (PATH, HOME, LANG) plus cfg.Env()
// plus RELEASE_NODE/RELEASE_COOKIE, and polls healthURL (a plain HTTP GET
// expected to return 200) until ready or timeout elapses. stdout/stderr are
// captured raw to files under workDir for postmortem debugging; every reader
// that carries them out of workDir (the tails in a startup-failure error, the
// harness's preserved test outputs) scrubs cfg.Secrets() first.
func StartRelease(
	ctx context.Context,
	releaseTarPath, releaseName, workDir string,
	cfg ReleaseEnv,
	healthURL string,
	timeout time.Duration,
) (*ReleaseProcess, error) {
	extractDir, err := ExtractRelease(releaseTarPath, releaseName, workDir)
	if err != nil {
		return nil, err
	}
	return StartExtractedRelease(ctx, extractDir, releaseName, workDir, cfg, healthURL, timeout)
}

// StartExtractedRelease starts a release already unpacked by ExtractRelease.
func StartExtractedRelease(
	ctx context.Context,
	extractDir, releaseName, workDir string,
	cfg ReleaseEnv,
	healthURL string,
	timeout time.Duration,
) (*ReleaseProcess, error) {

	binPath, err := findReleaseBin(extractDir, releaseName)
	if err != nil {
		return nil, err
	}

	nodeName := fmt.Sprintf("%s_vslice_%d@127.0.0.1", releaseName, time.Now().UnixNano())
	cookie := randomCookie()

	env := mergedEnv(cfg.Env(), map[string]string{
		"RELEASE_NODE":         nodeName,
		"RELEASE_COOKIE":       cookie,
		"RELEASE_DISTRIBUTION": "name",
	})

	stdoutPath := filepath.Join(workDir, releaseName+".stdout.log")
	stderrPath := filepath.Join(workDir, releaseName+".stderr.log")
	stdoutFile, err := os.Create(stdoutPath)
	if err != nil {
		return nil, fmt.Errorf("verticalslice: create stdout log: %w", err)
	}
	stderrFile, err := os.Create(stderrPath)
	if err != nil {
		_ = stdoutFile.Close()
		return nil, fmt.Errorf("verticalslice: create stderr log: %w", err)
	}

	cmd := exec.CommandContext(context.Background(), binPath, "start")
	cmd.Env = env
	cmd.Stdout = stdoutFile
	cmd.Stderr = stderrFile
	cmd.Dir = extractDir

	startErr := cmd.Start()
	_ = stdoutFile.Close()
	_ = stderrFile.Close()
	if startErr != nil {
		return nil, fmt.Errorf("verticalslice: start %s: %w", binPath, startErr)
	}

	p := &ReleaseProcess{
		Name:       releaseName,
		NodeName:   nodeName,
		Cookie:     cookie,
		HealthURL:  healthURL,
		RootDir:    extractDir,
		cmd:        cmd,
		exited:     make(chan struct{}),
		stdoutPath: stdoutPath,
		stderrPath: stderrPath,
		secrets:    cfg.Secrets(),
	}
	go func() {
		p.waitErr = cmd.Wait()
		close(p.exited)
	}()

	if err := p.waitHealthy(ctx, timeout); err != nil {
		p.Stop()
		return nil, err
	}

	return p, nil
}

func (p *ReleaseProcess) earlyExitError() error {
	var state any
	if p.cmd != nil {
		state = p.cmd.ProcessState
	}
	return fmt.Errorf(
		"%w: %s (%v)\n--- stdout tail ---\n%s\n--- stderr tail ---\n%s",
		errors.Join(errReleaseExited, p.waitErr), p.Name, state,
		tailFile(p.stdoutPath, 4000, p.secrets), tailFile(p.stderrPath, 4000, p.secrets),
	)
}

func (p *ReleaseProcess) waitHealthy(ctx context.Context, timeout time.Duration) error {
	waitCtx, cancel := context.WithTimeout(ctx, timeout)
	defer cancel()
	client := &http.Client{Timeout: 2 * time.Second}

	for waitCtx.Err() == nil {
		select {
		case <-p.exited:
			return p.earlyExitError()
		default:
		}

		req, err := http.NewRequestWithContext(waitCtx, http.MethodGet, p.HealthURL, nil)
		if err != nil {
			return fmt.Errorf("verticalslice: build health request for %s: %w", p.Name, err)
		}
		resp, err := client.Do(req)
		if err == nil {
			_ = resp.Body.Close()
			if resp.StatusCode == http.StatusOK {
				return nil
			}
		}

		timer := time.NewTimer(100 * time.Millisecond)
		select {
		case <-p.exited:
			timer.Stop()
			return p.earlyExitError()
		case <-waitCtx.Done():
			timer.Stop()
		case <-timer.C:
		}
	}

	return fmt.Errorf(
		"%w: %s at %s within %s\n--- stdout tail ---\n%s\n--- stderr tail ---\n%s",
		errors.Join(errReleaseUnhealthy, waitCtx.Err()), p.Name, p.HealthURL, timeout,
		tailFile(p.stdoutPath, 4000, p.secrets), tailFile(p.stderrPath, 4000, p.secrets),
	)
}

// RPC runs "bin/<releaseName> rpc <expr>" against the already-running
// release (same RELEASE_NODE/RELEASE_COOKIE it was started with) and returns
// trimmed stdout. Use for CNPG assertions via the release's own configured
// Ecto.Repo, and for task 0.12 groups E/F's lane-transport
// introspection/kill (Process.whereis/Process.exit against the names
// elixir/serviceradar_agent_gateway/lib/serviceradar_agent_gateway/lane_supervisor.ex's
// via/1 registers) -- there is no other black-box admin surface for either.
func (p *ReleaseProcess) RPC(ctx context.Context, expr string, timeout time.Duration) (string, error) {
	binPath, err := findReleaseBin(p.RootDir, p.Name)
	if err != nil {
		return "", err
	}

	rpcCtx, cancel := context.WithTimeout(ctx, timeout)
	defer cancel()

	cmd := exec.CommandContext(rpcCtx, binPath, "rpc", expr)
	cmd.WaitDelay = releaseCmdWaitDelay
	cmd.Env = mergedEnv(nil, map[string]string{
		"RELEASE_NODE":         p.NodeName,
		"RELEASE_COOKIE":       p.Cookie,
		"RELEASE_DISTRIBUTION": "name",
	})

	var out, errOut strings.Builder
	cmd.Stdout = &out
	cmd.Stderr = &errOut

	if err := cmd.Run(); err != nil {
		if ctxErr := rpcCtx.Err(); ctxErr != nil {
			return "", fmt.Errorf("verticalslice: rpc %q timed out or canceled after %s: %w\nstderr: %s", expr, timeout, ctxErr, errOut.String())
		}
		return "", fmt.Errorf("verticalslice: rpc %q failed: %w\nstderr: %s", expr, err, errOut.String())
	}
	return strings.TrimSpace(out.String()), nil
}

// Stop bounds the graceful stop command independently because the test
// context is canceled before cleanup. A stalled command skips the usual
// grace period before killing the release.
func (p *ReleaseProcess) Stop() {
	if p == nil || p.cmd == nil || p.cmd.Process == nil {
		return
	}
	select {
	case <-p.exited:
		return
	default:
	}

	stopTimedOut := false
	if binPath, err := findReleaseBin(p.RootDir, p.Name); err == nil {
		stopCtx, cancel := context.WithTimeout(context.Background(), releaseStopCommandTimeout)
		done := make(chan struct{})
		go func() {
			defer close(done)
			select {
			case <-p.exited:
				cancel()
			case <-stopCtx.Done():
			}
		}()

		stopCmd := exec.CommandContext(stopCtx, binPath, "stop")
		stopCmd.WaitDelay = releaseCmdWaitDelay
		stopCmd.Env = mergedEnv(nil, map[string]string{
			"RELEASE_NODE":         p.NodeName,
			"RELEASE_COOKIE":       p.Cookie,
			"RELEASE_DISTRIBUTION": "name",
		})
		_ = stopCmd.Run()
		stopTimedOut = errors.Is(stopCtx.Err(), context.DeadlineExceeded)
		cancel()
		<-done
	}

	select {
	case <-p.exited:
		return
	default:
	}

	if stopTimedOut {
		_ = p.cmd.Process.Kill()
		<-p.exited
		return
	}

	timer := time.NewTimer(releaseStopTimeout)
	defer timer.Stop()
	select {
	case <-p.exited:
	case <-timer.C:
		_ = p.cmd.Process.Kill()
		<-p.exited
	}
}

func findReleaseBin(extractDir, releaseName string) (string, error) {
	candidate := filepath.Join(extractDir, "bin", releaseName)
	if _, err := os.Stat(candidate); err == nil {
		return candidate, nil
	}

	// elixir_release output sometimes nests one extra directory level
	// (e.g. the tar's top-level entry is the release name itself); search
	// one level down before giving up.
	entries, err := os.ReadDir(extractDir)
	if err != nil {
		return "", fmt.Errorf("verticalslice: read %s: %w", extractDir, err)
	}
	for _, e := range entries {
		if !e.IsDir() {
			continue
		}
		nested := filepath.Join(extractDir, e.Name(), "bin", releaseName)
		if _, err := os.Stat(nested); err == nil {
			return nested, nil
		}
	}

	return "", fmt.Errorf("%w: bin/%s under %s", errReleaseBinNotFound, releaseName, extractDir)
}

func extractTarGz(tarGzPath, destDir string) error {
	f, err := os.Open(tarGzPath)
	if err != nil {
		return err
	}
	defer func() { _ = f.Close() }()

	gz, err := gzip.NewReader(f)
	if err != nil {
		return fmt.Errorf("gzip reader: %w", err)
	}
	defer func() { _ = gz.Close() }()

	tr := tar.NewReader(gz)
	for {
		hdr, err := tr.Next()
		if errors.Is(err, io.EOF) {
			break
		}
		if err != nil {
			return fmt.Errorf("tar next: %w", err)
		}

		target := filepath.Join(destDir, hdr.Name) //nolint:gosec // trusted, Bazel-built artifact

		switch hdr.Typeflag {
		case tar.TypeDir:
			if err := os.MkdirAll(target, 0o755); err != nil {
				return err
			}
		case tar.TypeReg:
			if err := os.MkdirAll(filepath.Dir(target), 0o755); err != nil {
				return err
			}
			out, err := os.OpenFile(target, os.O_CREATE|os.O_TRUNC|os.O_WRONLY, os.FileMode(hdr.Mode))
			if err != nil {
				return err
			}
			if _, err := io.Copy(out, tr); err != nil { //nolint:gosec // trusted, Bazel-built artifact
				_ = out.Close()
				return err
			}
			_ = out.Close()
		case tar.TypeSymlink:
			_ = os.Remove(target)
			if err := os.MkdirAll(filepath.Dir(target), 0o755); err != nil {
				return err
			}
			if err := os.Symlink(hdr.Linkname, target); err != nil {
				return err
			}
		}
	}
	return nil
}

func tailFile(path string, maxBytes int, secrets []string) string {
	data, err := os.ReadFile(path)
	if err != nil {
		return fmt.Sprintf("(could not read %s: %v)", path, err)
	}
	if len(data) > maxBytes {
		data = data[len(data)-maxBytes:]
	}
	return redactSecrets(string(data), secrets)
}

// redactSecrets replaces every occurrence of each non-empty secret in s with
// a placeholder.
func redactSecrets(s string, secrets []string) string {
	for _, secret := range secrets {
		if secret == "" {
			continue
		}
		s = strings.ReplaceAll(s, secret, "[REDACTED]")
	}
	return s
}

func mergedEnv(base map[string]string, overrides map[string]string) []string {
	m := map[string]string{}
	for _, k := range []string{"PATH", "HOME", "LANG", "LC_ALL", "TMPDIR"} {
		if v := os.Getenv(k); v != "" {
			m[k] = v
		}
	}
	for k, v := range base {
		m[k] = v
	}
	for k, v := range overrides {
		m[k] = v
	}

	out := make([]string, 0, len(m))
	for k, v := range m {
		out = append(out, k+"="+v)
	}
	return out
}

// randomCookie returns a fresh random Erlang distribution cookie, unique per
// test run so concurrent test runs on the same host never collide.
func randomCookie() string {
	b := make([]byte, 16)
	if _, err := cryptorand.Read(b); err != nil {
		// Extremely unlikely; fall back to a fixed value rather than panic --
		// a cookie collision only matters if two releases from DIFFERENT test
		// runs somehow share a host and node name, which they won't (node
		// names are also time-based and process-scoped).
		return "verticalslice-fallback-cookie"
	}
	return hex.EncodeToString(b)
}
