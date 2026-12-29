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
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"time"
)

// RunCollectorEnroll runs the attested collector enrollment workflow.
func RunCollectorEnroll(ctx context.Context, cfg *CollectorConfig) error {
	return runCollectorEnrollWithPolicy(ctx, cfg, defaultCollectorEnrollRetryPolicy(cfg.MaxWait))
}

func runCollectorEnrollWithPolicy(ctx context.Context, cfg *CollectorConfig, policy collectorRetryPolicy) error {
	if cfg == nil {
		return errCollectorActionRequired
	}
	if cfg.Mode != collectorModeKubernetes && cfg.Mode != collectorModeToken {
		return fmt.Errorf("%w: %q (expected kubernetes or token)", errCollectorModeInvalid, cfg.Mode)
	}
	if err := validateCollectorType(cfg.CollectorType); err != nil {
		return err
	}

	coreURL, err := normalizeCollectorCoreURL(cfg.CoreURL)
	if err != nil {
		return err
	}

	outputDir := strings.TrimSpace(cfg.OutputDir)
	if outputDir == "" {
		outputDir = collectorDefaultOutputDir
	}
	certName := strings.TrimSpace(cfg.CertName)
	if certName == "" {
		certName = cfg.CollectorType
	}

	if cfg.SkipIfValid {
		if leaf, _, err := loadExistingCertPair(outputDir, certName); err == nil && certHasRemainingFraction(leaf, time.Now()) {
			fmt.Fprintf(os.Stderr, "Existing certificate for %s is valid until %s (>1/3 lifetime remaining); skipping enrollment\n", certName, leaf.NotAfter.UTC().Format(time.RFC3339))
			return nil
		}
	}

	tokenFile := strings.TrimSpace(cfg.TokenFile)
	if cfg.Mode == collectorModeKubernetes && tokenFile == "" && strings.TrimSpace(cfg.Token) == "" {
		tokenFile = collectorDefaultTokenFile
	}
	// Fail fast if neither token nor token file can be obtained before generating keys.
	if _, err := resolveEnrollmentToken(cfg.Token, tokenFile); err != nil {
		return err
	}

	instanceID, err := resolveOrCreateInstanceID(cfg.Mode, outputDir, cfg.InstanceID)
	if err != nil {
		return err
	}

	workloadName := strings.TrimSpace(cfg.WorkloadName)
	if workloadName == "" {
		if host, hostErr := os.Hostname(); hostErr == nil {
			workloadName = host
		}
	}

	client, err := newCollectorHTTPClient(cfg.CAFile, nil)
	if err != nil {
		return err
	}

	subject := buildCollectorSubject(cfg.CollectorType, instanceID, cfg.Mode)
	keyPEM, csrPEM, _, err := generateCollectorKeyAndCSR(subject)
	if err != nil {
		return err
	}

	endpoint := coreURL + collectorEnrollPath
	resp, err := enrollWithRetry(ctx, client, endpoint, cfg, tokenFile, csrPEM, instanceID, workloadName, policy)
	if err != nil {
		return err
	}

	if strings.TrimSpace(resp.CertificatePEM) == "" {
		return errCollectorEmptyCert
	}
	if _, err := verifyCertMatchesKey([]byte(resp.CertificatePEM), keyPEM); err != nil {
		return err
	}

	if err := writeCollectorFilesAtomic(outputDir, certName, keyPEM, []byte(resp.CertificatePEM), []byte(resp.CAChainPEM)); err != nil {
		return err
	}

	fmt.Fprintf(os.Stderr, "Enrolled collector %s (mode=%s, instance=%s, generation=%d, expires=%s)\n",
		cfg.CollectorType, cfg.Mode, instanceID, resp.Generation, resp.ExpiresAt)
	return nil
}

func resolveEnrollmentToken(inlineToken, tokenFile string) (string, error) {
	if tokenFile != "" {
		data, err := os.ReadFile(tokenFile)
		if err != nil {
			if inline := strings.TrimSpace(inlineToken); inline != "" {
				return inline, nil
			}
			return "", fmt.Errorf("read enrollment token file %s: %w", tokenFile, err)
		}
		trimmed := strings.TrimSpace(string(data))
		if trimmed == "" {
			return "", fmt.Errorf("enrollment token file %s is empty", tokenFile)
		}
		return trimmed, nil
	}

	if inline := strings.TrimSpace(inlineToken); inline != "" {
		return inline, nil
	}
	return "", errCollectorTokenRequired
}

func resolveOrCreateInstanceID(mode, outputDir, explicit string) (string, error) {
	if id := strings.TrimSpace(explicit); id != "" {
		return id, nil
	}
	if mode == collectorModeKubernetes {
		return "", errCollectorInstanceIDReq
	}

	if err := os.MkdirAll(outputDir, collectorDirPerms); err != nil {
		return "", fmt.Errorf("create output directory %s: %w", outputDir, err)
	}

	idPath := filepath.Join(outputDir, collectorInstanceIDFile)
	if existing, err := os.ReadFile(idPath); err == nil {
		if id := strings.TrimSpace(string(existing)); id != "" {
			return id, nil
		}
	} else if !errors.Is(err, os.ErrNotExist) {
		return "", fmt.Errorf("read persisted instance id %s: %w", idPath, err)
	}

	id, err := generateUUIDv4()
	if err != nil {
		return "", err
	}
	if err := writeCollectorFileAtomic(idPath, []byte(id+"\n"), collectorKeyPerms); err != nil {
		return "", fmt.Errorf("persist instance id %s: %w", idPath, err)
	}
	return id, nil
}

func enrollWithRetry(
	ctx context.Context,
	client *http.Client,
	endpoint string,
	cfg *CollectorConfig,
	tokenFile string,
	csrPEM []byte,
	instanceID string,
	workloadName string,
	policy collectorRetryPolicy,
) (*collectorEnrollResponse, error) {
	deadline := time.Now().Add(policy.maxWait)
	delay := policy.initialDelay
	if delay <= 0 {
		delay = time.Second
	}
	maxDelay := policy.maxDelay
	if maxDelay <= 0 {
		maxDelay = 30 * time.Second
	}

	for attempt := 1; ; attempt++ {
		token, err := resolveEnrollmentToken(cfg.Token, tokenFile)
		if err != nil {
			return nil, err
		}

		reqPayload := collectorEnrollRequest{
			Mode:          cfg.Mode,
			CollectorType: cfg.CollectorType,
			Token:         token,
			CSRPEM:        string(csrPEM),
			InstanceID:    instanceID,
			WorkloadName:  workloadName,
			Namespace:     cfg.Namespace,
			NodeName:      cfg.NodeName,
			ImageDigest:   cfg.ImageDigest,
		}

		resp, callErr := doCollectorEnrollRequest(ctx, client, endpoint, reqPayload)
		if callErr == nil {
			return resp, nil
		}

		var apiErr *collectorAPIError
		if errors.As(callErr, &apiErr) && !apiErr.Retryable {
			return nil, callErr
		}
		if ctx.Err() != nil {
			return nil, ctx.Err()
		}

		wait := jitteredDuration(delay, policy.jitterRatio)
		remaining := time.Until(deadline)
		if remaining <= 0 {
			return nil, fmt.Errorf("collector enrollment failed after %d attempts (%s elapsed): %w", attempt, policy.maxWait, callErr)
		}
		if wait > remaining {
			wait = remaining
		}

		fmt.Fprintf(os.Stderr, "Collector enrollment attempt %d failed (%v); retrying in %s\n", attempt, callErr, wait.Round(time.Millisecond))

		timer := time.NewTimer(wait)
		select {
		case <-ctx.Done():
			timer.Stop()
			return nil, ctx.Err()
		case <-timer.C:
		}

		delay = nextBackoffDelay(delay, maxDelay)
	}
}

func doCollectorEnrollRequest(ctx context.Context, client *http.Client, endpoint string, payload collectorEnrollRequest) (*collectorEnrollResponse, error) {
	body, err := json.Marshal(payload)
	if err != nil {
		return nil, fmt.Errorf("encode enroll request: %w", err)
	}

	req, err := http.NewRequestWithContext(ctx, http.MethodPost, endpoint, bytes.NewReader(body))
	if err != nil {
		return nil, fmt.Errorf("build enroll request: %w", err)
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

	var result collectorEnrollResponse
	if err := json.NewDecoder(resp.Body).Decode(&result); err != nil {
		return nil, fmt.Errorf("decode enroll response: %w", err)
	}
	return &result, nil
}
