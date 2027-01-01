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
	"crypto/rand"
	"crypto/tls"
	"crypto/x509"
	"encoding/json"
	"fmt"
	"io"
	"math/big"
	"net"
	"net/http"
	"net/url"
	"os"
	"strings"
	"time"
)

type collectorEnrollRequest struct {
	Mode          string `json:"mode"`
	CollectorType string `json:"collector_type"`
	Token         string `json:"token"`
	CSRPEM        string `json:"csr_pem"`
	InstanceID    string `json:"instance_id"`
	WorkloadName  string `json:"workload_name,omitempty"`
	Namespace     string `json:"namespace,omitempty"`
	NodeName      string `json:"node_name,omitempty"`
	PodIP         string `json:"pod_ip,omitempty"`
	HostIP        string `json:"host_ip,omitempty"`
	ImageDigest   string `json:"image_digest,omitempty"`
}

type collectorEnrollResponse struct {
	CollectorID    string `json:"collector_id"`
	ComponentID    string `json:"component_id"`
	InstanceID     string `json:"instance_id"`
	Generation     int    `json:"generation"`
	CertificatePEM string `json:"certificate_pem"`
	CAChainPEM     string `json:"ca_chain_pem"`
	ExpiresAt      string `json:"expires_at"`
}

type collectorRenewRequest struct {
	CSRPEM     string `json:"csr_pem"`
	InstanceID string `json:"instance_id,omitempty"`
	Token      string `json:"token,omitempty"`
	PodIP      string `json:"pod_ip,omitempty"`
	HostIP     string `json:"host_ip,omitempty"`
}

type collectorRenewResponse struct {
	CertificatePEM string `json:"certificate_pem"`
	CAChainPEM     string `json:"ca_chain_pem"`
	ExpiresAt      string `json:"expires_at"`
	Generation     int    `json:"generation"`
}

type collectorErrorResponse struct {
	Error   string `json:"error"`
	Message string `json:"message"`
	Detail  string `json:"detail"`
}

type collectorAPIError struct {
	StatusCode int
	Code       string
	Message    string
	Retryable  bool
}

func (e *collectorAPIError) Error() string {
	hint := collectorErrorHint(e.Code)
	base := fmt.Sprintf("HTTP %d", e.StatusCode)
	if e.Code != "" {
		base += " " + e.Code
	}
	if e.Message != "" && e.Message != e.Code {
		base += ": " + e.Message
	}
	if hint != "" {
		return base + " (" + hint + ")"
	}
	return base
}

func collectorErrorHint(code string) string {
	switch code {
	case "collector_revoked":
		return "this collector is revoked; an operator must explicitly re-enroll it before pods can start"
	case "instance_revoked":
		return "this collector instance was individually revoked; replace the pod/container or re-enroll the collector"
	case "unauthorized_service_account":
		return "the ServiceAccount is not authorized for this collector_type in the attestation policy"
	default:
		return ""
	}
}

type collectorRetryPolicy struct {
	initialDelay time.Duration
	maxDelay     time.Duration
	maxWait      time.Duration
	jitterRatio  float64
}

func defaultCollectorEnrollRetryPolicy(maxWait time.Duration) collectorRetryPolicy {
	if maxWait <= 0 {
		maxWait = collectorDefaultMaxWait
	}
	return collectorRetryPolicy{
		initialDelay: time.Second,
		maxDelay:     30 * time.Second,
		maxWait:      maxWait,
		jitterRatio:  0.2,
	}
}

func defaultCollectorRenewRetryPolicy() collectorRetryPolicy {
	return collectorRetryPolicy{
		initialDelay: 2 * time.Second,
		maxDelay:     time.Minute,
		jitterRatio:  0.2,
	}
}

func normalizeCollectorCoreURL(raw string) (string, error) {
	trimmed := strings.TrimRight(strings.TrimSpace(raw), "/")
	if trimmed == "" {
		return "", errCoreURLRequired
	}

	parsed, err := url.Parse(trimmed)
	if err != nil {
		return "", fmt.Errorf("invalid --core-url %q: %w", raw, err)
	}
	if parsed.Host == "" {
		return "", fmt.Errorf("%w: %q", errCollectorCoreURLHost, raw)
	}

	switch strings.ToLower(parsed.Scheme) {
	case "https":
		return parsed.String(), nil
	case "http":
		if isLoopbackHost(parsed.Hostname()) {
			return parsed.String(), nil
		}
		return "", fmt.Errorf("%w: %s", errCollectorInsecureURL, raw)
	default:
		return "", fmt.Errorf("%w: %q", errCollectorCoreURLScheme, parsed.Scheme)
	}
}

func isLoopbackHost(host string) bool {
	if strings.EqualFold(host, "localhost") {
		return true
	}
	ip := net.ParseIP(host)
	return ip != nil && ip.IsLoopback()
}

func buildCollectorTLSConfig(caFile string) (*tls.Config, error) {
	tlsConfig := &tls.Config{
		MinVersion: tls.VersionTLS12,
	}
	if caFile != "" {
		caPEM, err := os.ReadFile(caFile)
		if err != nil {
			return nil, fmt.Errorf("read CA file %s: %w", caFile, err)
		}
		pool := x509.NewCertPool()
		if !pool.AppendCertsFromPEM(caPEM) {
			return nil, fmt.Errorf("%w: %s", errCollectorCAParseFailed, caFile)
		}
		tlsConfig.RootCAs = pool
	}
	return tlsConfig, nil
}

func newCollectorHTTPClient(caFile string, clientCert *tls.Certificate) (*http.Client, error) {
	tlsConfig, err := buildCollectorTLSConfig(caFile)
	if err != nil {
		return nil, err
	}
	if clientCert != nil {
		tlsConfig.Certificates = []tls.Certificate{*clientCert}
	}
	transport := http.DefaultTransport.(*http.Transport).Clone()
	transport.TLSClientConfig = tlsConfig
	return &http.Client{
		Transport: transport,
		Timeout:   collectorHTTPTimeout,
	}, nil
}

func doCollectorJSONRequest[Req, Resp any](ctx context.Context, client *http.Client, endpoint, opName string, payload Req) (*Resp, error) {
	body, err := json.Marshal(payload)
	if err != nil {
		return nil, fmt.Errorf("encode %s request: %w", opName, err)
	}

	req, err := http.NewRequestWithContext(ctx, http.MethodPost, endpoint, bytes.NewReader(body))
	if err != nil {
		return nil, fmt.Errorf("build %s request: %w", opName, err)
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

	var result Resp
	if err := json.NewDecoder(resp.Body).Decode(&result); err != nil {
		return nil, fmt.Errorf("decode %s response: %w", opName, err)
	}
	return &result, nil
}

func parseCollectorAPIError(statusCode int, body io.Reader) *collectorAPIError {
	raw, _ := io.ReadAll(io.LimitReader(body, collectorMaxErrorBodyBytes))
	trimmed := strings.TrimSpace(string(raw))

	apiErr := &collectorAPIError{
		StatusCode: statusCode,
		Retryable:  statusCode >= http.StatusInternalServerError || statusCode == http.StatusTooManyRequests || statusCode == http.StatusRequestTimeout,
	}

	var parsed collectorErrorResponse
	if trimmed != "" && json.Unmarshal([]byte(trimmed), &parsed) == nil {
		apiErr.Code = strings.TrimSpace(parsed.Error)
		if parsed.Message != "" {
			apiErr.Message = strings.TrimSpace(parsed.Message)
		} else if parsed.Detail != "" {
			apiErr.Message = strings.TrimSpace(parsed.Detail)
		}
	}
	if apiErr.Message == "" && apiErr.Code == "" {
		apiErr.Message = trimmed
	}
	if apiErr.Message == "" {
		apiErr.Message = http.StatusText(statusCode)
	}

	// Explicitly guarantee 401/403 never retry.
	if statusCode == http.StatusUnauthorized || statusCode == http.StatusForbidden {
		apiErr.Retryable = false
	}

	return apiErr
}

func jitteredDuration(base time.Duration, ratio float64) time.Duration {
	if base <= 0 || ratio <= 0 {
		return base
	}
	spread := int64(float64(base) * ratio)
	if spread <= 0 {
		return base
	}
	n, err := rand.Int(rand.Reader, big.NewInt(spread*2+1))
	if err != nil {
		return base
	}
	offset := n.Int64() - spread
	d := base + time.Duration(offset)
	if d < 0 {
		return 0
	}
	return d
}

func nextBackoffDelay(current, maxDelay time.Duration) time.Duration {
	next := current * 2
	if next <= 0 || next > maxDelay {
		return maxDelay
	}
	return next
}
