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

package verticalslice

import (
	"context"
	"errors"
	"fmt"
	"io"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"syscall"
	"time"
)

var (
	errWriterExit    = errors.New("verticalslice: telemetry-writer exited early")
	errWriterUnready = errors.New("verticalslice: telemetry-writer did not become ready")
)

// TelemetryWriterConfig configures one serviceradar-telemetry-writer subprocess.
type TelemetryWriterConfig struct {
	NATSURL           string
	NATSCredsFile     string
	CNPGHost          string
	CNPGPort          int
	CNPGDatabase      string
	CNPGUsername      string
	CNPGPassword      string
	CNPGSSLMode       string
	CNPGCAFile        string
	CNPGTLSServerName string
	HealthPort        int
	ReplicaID         string
}

// TelemetryWriterProcess is a running serviceradar-telemetry-writer OS subprocess.
type TelemetryWriterProcess struct {
	HealthURL string

	cmd        *exec.Cmd
	exited     chan struct{}
	waitErr    error
	stdoutPath string
	stderrPath string
	secrets    []string
}

// StartTelemetryWriter launches serviceradar-telemetry-writer against the
// embedded NATS broker and shard CNPG database and waits for /readyz.
func StartTelemetryWriter(
	ctx context.Context,
	binaryPath, workDir string,
	cfg TelemetryWriterConfig,
	timeout time.Duration,
) (*TelemetryWriterProcess, error) {
	if err := os.MkdirAll(workDir, 0o700); err != nil {
		return nil, fmt.Errorf("verticalslice: mkdir telemetry-writer workdir: %w", err)
	}

	pwPath := filepath.Join(workDir, "cnpg-password")
	if err := os.WriteFile(pwPath, []byte(cfg.CNPGPassword), 0o600); err != nil {
		return nil, fmt.Errorf("verticalslice: write telemetry-writer cnpg password file: %w", err)
	}

	sslMode := fixtureSSLMode(cfg.CNPGSSLMode)
	replicaID := cfg.ReplicaID
	if replicaID == "" {
		replicaID = "vslice-tw-0"
	}
	healthAddr := fmt.Sprintf("127.0.0.1:%d", cfg.HealthPort)
	args := []string{
		"--nats-url", cfg.NATSURL,
		"--nats-creds-file", cfg.NATSCredsFile,
		"--cnpg-host", cfg.CNPGHost,
		"--cnpg-port", fmt.Sprintf("%d", cfg.CNPGPort),
		"--cnpg-database", cfg.CNPGDatabase,
		"--cnpg-username", cfg.CNPGUsername,
		"--cnpg-password-file", pwPath,
		"--cnpg-sslmode", sslMode,
		"--workers", "1",
		"--no-pin-cores",
		"--ordered-blocks", "0",
		"--replica-id", replicaID,
		"--health-bind", healthAddr,
	}
	if cfg.CNPGCAFile != "" {
		args = append(args, "--cnpg-ca-file", cfg.CNPGCAFile)
	}
	if cfg.CNPGTLSServerName != "" {
		args = append(args, "--cnpg-tls-server-name", cfg.CNPGTLSServerName)
	}

	stdoutPath := filepath.Join(workDir, "serviceradar-telemetry-writer.stdout.log")
	stderrPath := filepath.Join(workDir, "serviceradar-telemetry-writer.stderr.log")
	stdoutFile, err := os.Create(stdoutPath)
	if err != nil {
		return nil, fmt.Errorf("verticalslice: create telemetry-writer stdout log: %w", err)
	}
	stderrFile, err := os.Create(stderrPath)
	if err != nil {
		_ = stdoutFile.Close()
		return nil, fmt.Errorf("verticalslice: create telemetry-writer stderr log: %w", err)
	}

	// The writer lives until Stop, beyond the initial readiness deadline.
	cmd := exec.CommandContext(context.Background(), binaryPath, args...)
	cmd.Env = mergedEnv(map[string]string{"RUST_LOG": "info"}, nil)
	cmd.Stdout = stdoutFile
	cmd.Stderr = stderrFile
	cmd.Dir = workDir

	startErr := cmd.Start()
	_ = stdoutFile.Close()
	_ = stderrFile.Close()
	if startErr != nil {
		return nil, fmt.Errorf("verticalslice: start %s: %w", binaryPath, startErr)
	}

	p := &TelemetryWriterProcess{
		HealthURL:  "http://" + healthAddr + "/readyz",
		cmd:        cmd,
		exited:     make(chan struct{}),
		stdoutPath: stdoutPath,
		stderrPath: stderrPath,
		secrets:    cnpgPasswordForms(cfg.CNPGPassword),
	}
	go func() {
		p.waitErr = cmd.Wait()
		close(p.exited)
	}()

	if err := p.waitReady(ctx, timeout); err != nil {
		p.Stop()
		return nil, err
	}
	return p, nil
}

func (p *TelemetryWriterProcess) waitReady(ctx context.Context, timeout time.Duration) error {
	waitCtx, cancel := context.WithTimeout(ctx, timeout)
	defer cancel()
	client := &http.Client{Timeout: 2 * time.Second}
	var lastStatus int
	var lastBody string
	var lastErr error

	for waitCtx.Err() == nil {
		select {
		case <-p.exited:
			return fmt.Errorf(
				"%w (%s)\n--- stdout tail ---\n%s\n--- stderr tail ---\n%s",
				errors.Join(errWriterExit, p.waitErr), p.cmd.ProcessState, tailFile(p.stdoutPath, 4000, p.secrets), tailFile(p.stderrPath, 4000, p.secrets),
			)
		default:
		}

		req, err := http.NewRequestWithContext(waitCtx, http.MethodGet, p.HealthURL, nil)
		if err != nil {
			return fmt.Errorf("build telemetry-writer readiness request: %w", err)
		}
		resp, err := client.Do(req)
		if err == nil {
			body, _ := io.ReadAll(io.LimitReader(resp.Body, 4096))
			_ = resp.Body.Close()
			lastStatus = resp.StatusCode
			lastBody = string(body)
			lastErr = nil
			if resp.StatusCode == http.StatusOK {
				return nil
			}
		} else {
			lastErr = err
		}

		timer := time.NewTimer(100 * time.Millisecond)
		select {
		case <-p.exited:
			timer.Stop()
			return fmt.Errorf(
				"%w (%s)\n--- stdout tail ---\n%s\n--- stderr tail ---\n%s",
				errors.Join(errWriterExit, p.waitErr), p.cmd.ProcessState, tailFile(p.stdoutPath, 4000, p.secrets), tailFile(p.stderrPath, 4000, p.secrets),
			)
		case <-waitCtx.Done():
			timer.Stop()
		case <-timer.C:
		}
	}

	return fmt.Errorf(
		"%w at %s within %s (last status=%d body=%s)\n--- stdout tail ---\n%s\n--- stderr tail ---\n%s",
		errors.Join(errWriterUnready, lastErr, waitCtx.Err()), p.HealthURL, timeout, lastStatus, redactSecrets(lastBody, p.secrets),
		tailFile(p.stdoutPath, 4000, p.secrets), tailFile(p.stderrPath, 4000, p.secrets),
	)
}

// Stop sends SIGTERM and waits briefly before falling back to SIGKILL.
func (p *TelemetryWriterProcess) Stop() {
	if p == nil || p.cmd == nil || p.cmd.Process == nil {
		return
	}
	_ = p.cmd.Process.Signal(syscall.SIGTERM)
	select {
	case <-p.exited:
	case <-time.After(10 * time.Second):
		_ = p.cmd.Process.Kill()
		<-p.exited
	}
}
