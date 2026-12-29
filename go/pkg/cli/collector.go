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
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/json"
	"encoding/pem"
	"flag"
	"fmt"
	"io"
	"math/big"
	"net"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"time"
)

const (
	collectorActionEnroll = "enroll"
	collectorActionRenew  = "renew"

	collectorModeKubernetes = "kubernetes"
	collectorModeToken      = "token"

	collectorDefaultOutputDir = "/var/run/serviceradar/certs"
	collectorDefaultTokenFile = "/var/run/secrets/serviceradar/enrollment/token"
	collectorDefaultMaxWait   = 5 * time.Minute

	collectorEnrollPath = "/api/collectors/enroll/attested"
	collectorRenewPath  = "/api/collectors/renew"

	collectorInstanceIDFile = ".instance-id"
	collectorRootCertFile   = "root.pem"
	collectorCAChainFile    = "ca-chain.pem"

	collectorDirPerms  = 0o700
	collectorKeyPerms  = 0o600
	collectorCertPerms = 0o644

	collectorMaxErrorBodyBytes = 8192
	collectorHTTPTimeout       = 30 * time.Second
)

func validCollectorTypes() []string {
	return []string{
		"flow_collector",
		"log_collector",
		"trapd",
		"bmp",
		"gnmi",
		"k8s_inventory",
		"trivy_sidecar",
		"falcosidekick",
	}
}

// CollectorConfig holds configuration for `srctl collector enroll|renew`.
type CollectorConfig struct {
	Action        string
	Mode          string
	CollectorType string
	CoreURL       string
	CAFile        string
	TokenFile     string
	Token         string
	OutputDir     string
	CertName      string
	InstanceID    string
	WorkloadName  string
	Namespace     string
	NodeName      string
	ImageDigest   string
	MaxWait       time.Duration
	SkipIfValid   bool
	CheckInterval time.Duration
	ReloadPIDFile string
	ReloadSignal  string
}

type collectorEnrollRequest struct {
	Mode          string `json:"mode"`
	CollectorType string `json:"collector_type"`
	Token         string `json:"token"`
	CSRPEM        string `json:"csr_pem"`
	InstanceID    string `json:"instance_id"`
	WorkloadName  string `json:"workload_name,omitempty"`
	Namespace     string `json:"namespace,omitempty"`
	NodeName      string `json:"node_name,omitempty"`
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

// CollectorHandler parses `srctl collector <enroll|renew|render|create> ...` subcommands.
type CollectorHandler struct{}

// Parse parses arguments for the collector subcommand.
func (CollectorHandler) Parse(args []string, cfg *CmdConfig) error {
	if len(args) == 0 {
		return errCollectorActionRequired
	}

	action := strings.ToLower(strings.TrimSpace(args[0]))
	cfg.CollectorCommand = action

	switch action {
	case collectorActionEnroll:
		if isGNMICollectorEnrollArgs(args[1:]) {
			return parseCollectorFlags("collector "+action, args[1:], cfg)
		}
		cc := &CollectorConfig{Action: action}
		if err := parseCollectorEnrollFlags(args[1:], cc); err != nil {
			return err
		}
		cfg.Collector = cc
		return nil
	case collectorActionRenew:
		cc := &CollectorConfig{Action: action}
		if err := parseCollectorRenewFlags(args[1:], cc); err != nil {
			return err
		}
		cfg.Collector = cc
		return nil
	case collectorCommandRender, collectorCommandCreate:
		return parseCollectorFlags("collector "+action, args[1:], cfg)
	default:
		return fmt.Errorf("%w: %s (expected enroll, renew, render, or create)", errCollectorUnknownAction, action)
	}
}

func isGNMICollectorEnrollArgs(args []string) bool {
	for _, arg := range args {
		if !strings.HasPrefix(arg, "-") {
			continue
		}
		name := strings.TrimLeft(arg, "-")
		if idx := strings.IndexByte(name, '='); idx >= 0 {
			name = name[:idx]
		}
		switch name {
		case "pool-id", "replica-id", "target-nats", "edge-site", "nats-url",
			"ha-pair", "replicas", "desired-bucket", "lease-bucket", "partition",
			"output", "config-dir", "config-file", "cert-dir", "creds-dir",
			"api-key", "bearer", "force":
			return true
		}
	}
	return false
}

func parseCollectorEnrollFlags(args []string, cc *CollectorConfig) error {
	fs := flag.NewFlagSet("collector enroll", flag.ExitOnError)

	mode := fs.String("mode", envOrDefault(os.LookupEnv, "SERVICERADAR_ENROLL_MODE", ""), "Enrollment mode: kubernetes or token")
	collectorType := fs.String("collector-type", envOrDefault(os.LookupEnv, "SERVICERADAR_COLLECTOR_TYPE", ""), "Collector type (e.g. flow_collector, log_collector, trapd, bmp, gnmi, k8s_inventory, trivy_sidecar)")
	coreURL := fs.String("core-url", envOrDefault(os.LookupEnv, "SERVICERADAR_CORE_URL", ""), "HTTPS Core API base URL")
	caFile := fs.String("ca-file", envOrDefault(os.LookupEnv, "SERVICERADAR_CA_FILE", ""), "CA bundle path (root.pem) for verifying Core TLS")
	tokenFile := fs.String("token-file", envOrDefault(os.LookupEnv, "SERVICERADAR_ENROLL_TOKEN_FILE", ""), "Path to projected ServiceAccount token or bootstrap token file")
	token := fs.String("token", envOrDefault(os.LookupEnv, "SERVICERADAR_ENROLL_TOKEN", ""), "Bootstrap enrollment token (token mode)")
	outputDir := fs.String("output-dir", envOrDefault(os.LookupEnv, "SERVICERADAR_CERT_DIR", collectorDefaultOutputDir), "Output directory for generated keypair and signed certificates")
	certName := fs.String("cert-name", envOrDefault(os.LookupEnv, "SERVICERADAR_CERT_NAME", ""), "Certificate file base name (defaults to --collector-type)")
	instanceID := fs.String("instance-id", firstEnv("POD_UID", "SERVICERADAR_INSTANCE_ID"), "Unique instance identifier (pod UID or container instance ID)")
	workloadName := fs.String("workload-name", firstEnv("POD_NAME", "HOSTNAME"), "Workload name (pod name or container hostname)")
	namespace := fs.String("namespace", envOrDefault(os.LookupEnv, "POD_NAMESPACE", ""), "Kubernetes namespace (optional)")
	nodeName := fs.String("node-name", envOrDefault(os.LookupEnv, "NODE_NAME", ""), "Kubernetes node name (optional)")
	imageDigest := fs.String("image-digest", envOrDefault(os.LookupEnv, "SERVICERADAR_IMAGE_DIGEST", ""), "Container image digest (optional)")
	maxWait := fs.Duration("max-wait", collectorDefaultMaxWait, "Maximum time to retry transient errors while Core starts up")
	skipIfValid := fs.Bool("skip-if-valid", false, "Skip enrollment if an existing certificate has more than 1/3 lifetime remaining")

	if err := fs.Parse(args); err != nil {
		return fmt.Errorf("parsing collector enroll flags: %w", err)
	}

	cc.Mode = strings.ToLower(strings.TrimSpace(*mode))
	cc.CollectorType = strings.ToLower(strings.TrimSpace(*collectorType))
	cc.CoreURL = strings.TrimSpace(*coreURL)
	cc.CAFile = strings.TrimSpace(*caFile)
	cc.TokenFile = strings.TrimSpace(*tokenFile)
	cc.Token = strings.TrimSpace(*token)
	cc.OutputDir = strings.TrimSpace(*outputDir)
	cc.CertName = strings.TrimSpace(*certName)
	cc.InstanceID = strings.TrimSpace(*instanceID)
	cc.WorkloadName = strings.TrimSpace(*workloadName)
	cc.Namespace = strings.TrimSpace(*namespace)
	cc.NodeName = strings.TrimSpace(*nodeName)
	cc.ImageDigest = strings.TrimSpace(*imageDigest)
	cc.MaxWait = *maxWait
	cc.SkipIfValid = *skipIfValid

	return nil
}

func parseCollectorRenewFlags(args []string, cc *CollectorConfig) error {
	fs := flag.NewFlagSet("collector renew", flag.ExitOnError)

	defaultDir := envOrDefault(os.LookupEnv, "SERVICERADAR_CERT_DIR", collectorDefaultOutputDir)
	collectorType := fs.String("collector-type", envOrDefault(os.LookupEnv, "SERVICERADAR_COLLECTOR_TYPE", ""), "Collector type (optional fallback for --cert-name and CSR subject)")
	coreURL := fs.String("core-url", envOrDefault(os.LookupEnv, "SERVICERADAR_CORE_URL", ""), "HTTPS Core API base URL")
	caFile := fs.String("ca-file", envOrDefault(os.LookupEnv, "SERVICERADAR_CA_FILE", ""), "CA bundle path (root.pem) for verifying Core TLS")
	tokenFile := fs.String("token-file", envOrDefault(os.LookupEnv, "SERVICERADAR_ENROLL_TOKEN_FILE", ""), "Optional path to projected ServiceAccount token sent on renewal")
	certDir := defaultDir
	fs.StringVar(&certDir, "cert-dir", defaultDir, "Directory containing current certificate and private key")
	fs.StringVar(&certDir, "output-dir", defaultDir, "Alias for --cert-dir")
	certName := fs.String("cert-name", envOrDefault(os.LookupEnv, "SERVICERADAR_CERT_NAME", ""), "Certificate file base name (defaults to --collector-type)")
	instanceID := fs.String("instance-id", firstEnv("POD_UID", "SERVICERADAR_INSTANCE_ID"), "Instance identifier (defaults to .instance-id in cert dir if present)")
	checkInterval := fs.Duration("check-interval", 0, "Optional maximum sleep interval between certificate checks (0 sleeps until renewal deadline)")
	reloadPIDFile := fs.String("reload-pid-file", "", "Optional PID file to signal after swapping the certificate and key")
	reloadSignal := fs.String("reload-signal", "SIGHUP", "Signal to send to --reload-pid-file after renewal")

	if err := fs.Parse(args); err != nil {
		return fmt.Errorf("parsing collector renew flags: %w", err)
	}

	cc.CollectorType = strings.ToLower(strings.TrimSpace(*collectorType))
	cc.CoreURL = strings.TrimSpace(*coreURL)
	cc.CAFile = strings.TrimSpace(*caFile)
	cc.TokenFile = strings.TrimSpace(*tokenFile)
	cc.OutputDir = strings.TrimSpace(certDir)
	cc.CertName = strings.TrimSpace(*certName)
	cc.InstanceID = strings.TrimSpace(*instanceID)
	cc.CheckInterval = *checkInterval
	cc.ReloadPIDFile = strings.TrimSpace(*reloadPIDFile)
	cc.ReloadSignal = strings.TrimSpace(*reloadSignal)

	return nil
}

// RunCollectorCommand dispatches `srctl collector <enroll|renew|render|create>`.
func RunCollectorCommand(cfg *CmdConfig) error {
	if cfg == nil {
		return errCollectorActionRequired
	}

	if cfg.Collector != nil {
		ctx, cancel := notifyShutdownSignals()
		defer cancel()

		switch cfg.Collector.Action {
		case collectorActionEnroll:
			return RunCollectorEnroll(ctx, cfg.Collector)
		case collectorActionRenew:
			return RunCollectorRenew(ctx, cfg.Collector)
		default:
			return fmt.Errorf("%w: %s", errCollectorUnknownAction, cfg.Collector.Action)
		}
	}

	switch cfg.CollectorCommand {
	case collectorCommandEnroll:
		return runCollectorEnroll(cfg)
	case collectorCommandRender:
		return runCollectorRender(cfg)
	case collectorCommandCreate:
		return runCollectorCreate(cfg)
	default:
		return errCollectorActionRequired
	}
}

func firstEnv(keys ...string) string {
	for _, key := range keys {
		if v := strings.TrimSpace(os.Getenv(key)); v != "" {
			return v
		}
	}
	return ""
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

func validateCollectorType(collectorType string) error {
	if collectorType == "" {
		return errCollectorTypeRequired
	}
	types := validCollectorTypes()
	if !slices.Contains(types, collectorType) {
		return fmt.Errorf("%w: %q (supported: %s)", errCollectorTypeInvalid, collectorType, strings.Join(types, ", "))
	}
	return nil
}

func collectorCertPaths(outputDir, certName string) (certPath, keyPath, rootPath, chainPath string) {
	return filepath.Join(outputDir, certName+".pem"),
		filepath.Join(outputDir, certName+"-key.pem"),
		filepath.Join(outputDir, collectorRootCertFile),
		filepath.Join(outputDir, collectorCAChainFile)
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

func generateCollectorKeyAndCSR(subject pkix.Name) (keyPEM, csrPEM []byte, err error) {
	privKey, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		return nil, nil, fmt.Errorf("generate ECDSA P-256 key: %w", err)
	}

	keyDER, err := x509.MarshalPKCS8PrivateKey(privKey)
	if err != nil {
		return nil, nil, fmt.Errorf("marshal private key: %w", err)
	}
	keyPEM = pem.EncodeToMemory(&pem.Block{Type: "PRIVATE KEY", Bytes: keyDER})

	csrDER, err := x509.CreateCertificateRequest(rand.Reader, &x509.CertificateRequest{
		Subject:            subject,
		SignatureAlgorithm: x509.ECDSAWithSHA256,
	}, privKey)
	if err != nil {
		return nil, nil, fmt.Errorf("create CSR: %w", err)
	}
	csrPEM = pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE REQUEST", Bytes: csrDER})

	return keyPEM, csrPEM, nil
}

func buildCollectorSubject(collectorType, instanceID, mode string) pkix.Name {
	ou := "Kubernetes"
	if mode == collectorModeToken {
		ou = "DockerCompose"
	}
	return pkix.Name{
		CommonName:         fmt.Sprintf("collector.%s.%s", collectorType, shortInstanceID(instanceID)),
		OrganizationalUnit: []string{ou},
		Organization:       []string{"ServiceRadar"},
	}
}

func shortInstanceID(instanceID string) string {
	var b strings.Builder
	for _, r := range strings.ToLower(instanceID) {
		if (r >= 'a' && r <= 'z') || (r >= '0' && r <= '9') {
			b.WriteRune(r)
			if b.Len() == 12 {
				break
			}
		}
	}
	if b.Len() == 0 {
		return "instance"
	}
	return b.String()
}

func verifyCertMatchesKey(certPEM, keyPEM []byte) error {
	tlsPair, err := tls.X509KeyPair(certPEM, keyPEM)
	if err != nil {
		return fmt.Errorf("issued certificate does not match generated private key: %w", err)
	}
	if _, err := x509.ParseCertificate(tlsPair.Certificate[0]); err != nil {
		return fmt.Errorf("parse issued leaf certificate: %w", err)
	}
	return nil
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

func writeCollectorFilesAtomic(outputDir, certName string, keyPEM, certPEM, caChainPEM []byte) error {
	if err := os.MkdirAll(outputDir, collectorDirPerms); err != nil {
		return fmt.Errorf("create output directory %s: %w", outputDir, err)
	}

	certPath, keyPath, rootPath, chainPath := collectorCertPaths(outputDir, certName)

	// Write private key first with 0600 permissions, then the matching certificate.
	if err := writeCollectorFileAtomic(keyPath, keyPEM, collectorKeyPerms); err != nil {
		return fmt.Errorf("write private key %s: %w", keyPath, err)
	}
	if err := writeCollectorFileAtomic(certPath, certPEM, collectorCertPerms); err != nil {
		return fmt.Errorf("write certificate %s: %w", certPath, err)
	}
	if len(caChainPEM) > 0 {
		if err := writeCollectorFileAtomic(chainPath, caChainPEM, collectorCertPerms); err != nil {
			return fmt.Errorf("write CA chain %s: %w", chainPath, err)
		}
		if err := writeCollectorFileAtomic(rootPath, caChainPEM, collectorCertPerms); err != nil {
			return fmt.Errorf("write root CA %s: %w", rootPath, err)
		}
	}

	return nil
}

func writeCollectorFileAtomic(path string, data []byte, mode os.FileMode) error {
	dir := filepath.Dir(path)
	tmp, err := os.CreateTemp(dir, ".tmp-*")
	if err != nil {
		return fmt.Errorf("create temp file in %s: %w", dir, err)
	}

	tmpName := tmp.Name()
	defer func() { _ = os.Remove(tmpName) }()

	if _, err := tmp.Write(data); err != nil {
		_ = tmp.Close()
		return fmt.Errorf("write temp file: %w", err)
	}
	if err := tmp.Sync(); err != nil {
		_ = tmp.Close()
		return fmt.Errorf("sync temp file: %w", err)
	}
	if err := tmp.Close(); err != nil {
		return fmt.Errorf("close temp file: %w", err)
	}
	if err := os.Chmod(tmpName, mode); err != nil {
		return fmt.Errorf("chmod temp file: %w", err)
	}
	if err := os.Rename(tmpName, path); err != nil {
		return fmt.Errorf("rename temp file to %s: %w", path, err)
	}
	return nil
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

func generateUUIDv4() (string, error) {
	var b [16]byte
	if _, err := rand.Read(b[:]); err != nil {
		return "", fmt.Errorf("generate random UUID: %w", err)
	}
	b[6] = (b[6] & 0x0f) | 0x40 // version 4
	b[8] = (b[8] & 0x3f) | 0x80 // RFC 4122 variant
	return fmt.Sprintf("%x-%x-%x-%x-%x", b[0:4], b[4:6], b[6:8], b[8:10], b[10:16]), nil
}

func readLeafCert(certPath string) (*x509.Certificate, error) {
	data, err := os.ReadFile(certPath)
	if err != nil {
		return nil, err
	}
	block, _ := pem.Decode(data)
	if block == nil {
		return nil, fmt.Errorf("%w: %s", errCollectorCertPEMMissing, certPath)
	}
	cert, err := x509.ParseCertificate(block.Bytes)
	if err != nil {
		return nil, fmt.Errorf("parse certificate %s: %w", certPath, err)
	}
	return cert, nil
}

func loadExistingCertPair(outputDir, certName string) (*x509.Certificate, tls.Certificate, error) {
	certPath, keyPath, _, _ := collectorCertPaths(outputDir, certName)
	tlsPair, err := tls.LoadX509KeyPair(certPath, keyPath)
	if err != nil {
		return nil, tls.Certificate{}, err
	}
	leaf, err := x509.ParseCertificate(tlsPair.Certificate[0])
	if err != nil {
		return nil, tls.Certificate{}, fmt.Errorf("parse leaf certificate %s: %w", certPath, err)
	}
	return leaf, tlsPair, nil
}

func certHasRemainingFraction(cert *x509.Certificate, now time.Time) bool {
	if cert == nil {
		return false
	}
	if now.Before(cert.NotBefore) || !now.Before(cert.NotAfter) {
		return false
	}
	total := cert.NotAfter.Sub(cert.NotBefore)
	if total <= 0 {
		return false
	}
	remaining := cert.NotAfter.Sub(now)
	return remaining > time.Duration(float64(total)/3.0)
}
