/*
 * Copyright 2025 Carver Automation Corporation.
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

package cli

import (
	"bytes"
	"context"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"time"
)

const (
	collectorRenewLifetimeFraction = 2.0 / 3.0
	collectorRenewMaxJitter        = 5 * time.Minute
	collectorRenewJitterRatio      = 0.02
	collectorRenewMinBufferRatio   = 0.1
)

// RunCollectorRenew runs the long-running mTLS certificate renewal loop.
func RunCollectorRenew(ctx context.Context, cfg *CollectorConfig) error {
	return runCollectorRenewWithPolicy(ctx, cfg, defaultCollectorRenewRetryPolicy())
}

func runCollectorRenewWithPolicy(ctx context.Context, cfg *CollectorConfig, policy collectorRetryPolicy) error {
	if cfg == nil {
		return errCollectorActionRequired
	}

	coreURL, err := normalizeCollectorCoreURL(cfg.CoreURL)
	if err != nil {
		return err
	}

	certDir := strings.TrimSpace(cfg.OutputDir)
	if certDir == "" {
		certDir = collectorDefaultOutputDir
	}

	certName := strings.TrimSpace(cfg.CertName)
	if certName == "" {
		certName = strings.TrimSpace(cfg.CollectorType)
	}
	if certName == "" {
		return errCollectorCertNameReq
	}

	reloadSignalName := strings.TrimSpace(cfg.ReloadSignal)
	if reloadSignalName == "" {
		reloadSignalName = "SIGHUP"
	}
	if cfg.ReloadPIDFile != "" {
		if _, err := parseReloadSignal(reloadSignalName); err != nil {
			return err
		}
	}

	endpoint := coreURL + collectorRenewPath
	retryDelay := policy.initialDelay
	if retryDelay <= 0 {
		retryDelay = 2 * time.Second
	}
	maxDelay := policy.maxDelay
	if maxDelay <= 0 {
		maxDelay = time.Minute
	}

	for {
		if ctx.Err() != nil {
			return nil
		}

		certPath, _, _, _ := collectorCertPaths(certDir, certName)
		leaf, err := readLeafCert(certPath)
		if err != nil {
			fmt.Fprintf(os.Stderr, "Failed to read current certificate %s: %v; retrying in %s\n", certPath, err, retryDelay)
			if err := sleepWithContext(ctx, jitteredDuration(retryDelay, policy.jitterRatio)); err != nil {
				return nil
			}
			retryDelay = nextBackoffDelay(retryDelay, maxDelay)
			continue
		}

		renewAt := computeRenewalTime(leaf.NotBefore, leaf.NotAfter, true)
		wait := time.Until(renewAt)
		if wait > 0 {
			if cfg.CheckInterval > 0 && wait > cfg.CheckInterval {
				wait = cfg.CheckInterval
			}
			if err := sleepWithContext(ctx, wait); err != nil {
				return nil
			}
			// If check-interval woke us early, re-read disk cert and recompute deadline.
			if cfg.CheckInterval > 0 {
				continue
			}
		}

		err = performCollectorRenewal(ctx, endpoint, cfg, certDir, certName, reloadSignalName)
		if err == nil {
			retryDelay = policy.initialDelay
			if retryDelay <= 0 {
				retryDelay = 2 * time.Second
			}
			continue
		}

		var apiErr *collectorAPIError
		if errors.As(err, &apiErr) && !apiErr.Retryable {
			return err
		}
		if ctx.Err() != nil {
			return nil
		}

		sleepFor := jitteredDuration(retryDelay, policy.jitterRatio)
		fmt.Fprintf(os.Stderr, "Collector certificate renewal failed (%v); retrying in %s\n", err, sleepFor.Round(time.Millisecond))
		if err := sleepWithContext(ctx, sleepFor); err != nil {
			return nil
		}
		retryDelay = nextBackoffDelay(retryDelay, maxDelay)
	}
}

func computeRenewalTime(notBefore, notAfter time.Time, withJitter bool) time.Time {
	total := notAfter.Sub(notBefore)
	if total <= 0 {
		return notBefore
	}

	target := notBefore.Add(time.Duration(float64(total) * collectorRenewLifetimeFraction))
	if !withJitter {
		return target
	}

	maxJitter := time.Duration(float64(total) * collectorRenewJitterRatio)
	if maxJitter > collectorRenewMaxJitter {
		maxJitter = collectorRenewMaxJitter
	}
	if maxJitter > 0 {
		jittered := jitteredDuration(maxJitter, 1.0) - maxJitter
		target = target.Add(jittered)
	}

	if target.Before(notBefore) {
		return notBefore
	}
	latest := notAfter.Add(-time.Duration(float64(total) * collectorRenewMinBufferRatio))
	if target.After(latest) {
		return latest
	}
	return target
}

func performCollectorRenewal(ctx context.Context, endpoint string, cfg *CollectorConfig, certDir, certName, reloadSignalName string) error {
	leaf, clientCert, err := loadExistingCertPair(certDir, certName)
	if err != nil {
		return fmt.Errorf("load current client certificate pair: %w", err)
	}

	client, err := newCollectorHTTPClient(cfg.CAFile, &clientCert)
	if err != nil {
		return err
	}

	instanceID := resolveRenewInstanceID(certDir, cfg.InstanceID)
	subject := renewalSubject(leaf, cfg.CollectorType, instanceID)
	keyPEM, csrPEM, _, err := generateCollectorKeyAndCSR(subject)
	if err != nil {
		return err
	}

	token := readOptionalTokenFile(cfg.TokenFile)
	payload := collectorRenewRequest{
		CSRPEM:     string(csrPEM),
		InstanceID: instanceID,
		Token:      token,
	}

	resp, err := doCollectorRenewRequest(ctx, client, endpoint, payload)
	if err != nil {
		return err
	}

	if strings.TrimSpace(resp.CertificatePEM) == "" {
		return errCollectorEmptyCert
	}
	if _, err := verifyCertMatchesKey([]byte(resp.CertificatePEM), keyPEM); err != nil {
		return err
	}

	if err := writeCollectorFilesAtomic(certDir, certName, keyPEM, []byte(resp.CertificatePEM), []byte(resp.CAChainPEM)); err != nil {
		return err
	}

	fmt.Fprintf(os.Stderr, "Renewed collector certificate %s (instance=%s, generation=%d, expires=%s)\n",
		certName, instanceID, resp.Generation, resp.ExpiresAt)

	if cfg.ReloadPIDFile != "" {
		if err := sendReloadSignal(cfg.ReloadPIDFile, reloadSignalName); err != nil {
			fmt.Fprintf(os.Stderr, "Warning: failed to signal %s to PID in %s: %v\n", reloadSignalName, cfg.ReloadPIDFile, err)
		}
	}

	return nil
}

func resolveRenewInstanceID(certDir, explicit string) string {
	if id := strings.TrimSpace(explicit); id != "" {
		return id
	}
	data, err := os.ReadFile(filepath.Join(certDir, collectorInstanceIDFile))
	if err != nil {
		return ""
	}
	return strings.TrimSpace(string(data))
}

func renewalSubject(leaf *x509.Certificate, collectorType, instanceID string) pkix.Name {
	if leaf != nil && leaf.Subject.CommonName != "" {
		return leaf.Subject
	}
	if collectorType == "" {
		collectorType = "collector"
	}
	return buildCollectorSubject(collectorType, instanceID, collectorModeKubernetes)
}

func readOptionalTokenFile(path string) string {
	trimmedPath := strings.TrimSpace(path)
	if trimmedPath == "" {
		return ""
	}
	data, err := os.ReadFile(trimmedPath)
	if err != nil {
		return ""
	}
	return strings.TrimSpace(string(data))
}

func doCollectorRenewRequest(ctx context.Context, client *http.Client, endpoint string, payload collectorRenewRequest) (*collectorRenewResponse, error) {
	body, err := json.Marshal(payload)
	if err != nil {
		return nil, fmt.Errorf("encode renew request: %w", err)
	}

	req, err := http.NewRequestWithContext(ctx, http.MethodPost, endpoint, bytes.NewReader(body))
	if err != nil {
		return nil, fmt.Errorf("build renew request: %w", err)
	}
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("Accept", "application/json")

	resp, err := client.Do(req)
	if err != nil {
		return nil, fmt.Errorf("request %s: %w", endpoint, err)
	}
	defer func() { _ = resp.Body.Close() }()

	if resp.StatusCode != http.StatusOK && resp.StatusCode != http.StatusCreated {
		return nil, parseCollectorAPIError(resp.StatusCode, resp.Body)
	}

	var result collectorRenewResponse
	if err := json.NewDecoder(resp.Body).Decode(&result); err != nil {
		return nil, fmt.Errorf("decode renew response: %w", err)
	}
	return &result, nil
}

func sendReloadSignal(pidFile, signalName string) error {
	raw, err := os.ReadFile(pidFile)
	if err != nil {
		return fmt.Errorf("read PID file: %w", err)
	}
	pid, err := strconv.Atoi(strings.TrimSpace(string(raw)))
	if err != nil || pid <= 0 {
		return fmt.Errorf("invalid PID %q", strings.TrimSpace(string(raw)))
	}
	sig, err := parseReloadSignal(signalName)
	if err != nil {
		return err
	}
	proc, err := os.FindProcess(pid)
	if err != nil {
		return fmt.Errorf("find process %d: %w", pid, err)
	}
	if err := proc.Signal(sig); err != nil {
		return fmt.Errorf("signal process %d: %w", pid, err)
	}
	return nil
}

func sleepWithContext(ctx context.Context, d time.Duration) error {
	if d <= 0 {
		return ctx.Err()
	}
	timer := time.NewTimer(d)
	defer timer.Stop()
	select {
	case <-ctx.Done():
		return ctx.Err()
	case <-timer.C:
		return nil
	}
}
