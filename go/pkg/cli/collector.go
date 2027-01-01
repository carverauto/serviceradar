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
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/pem"
	"flag"
	"fmt"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"time"
)

const (
	collectorActionEnroll = "enroll"
	collectorActionRenew  = "renew"

	collectorConfigDirFlag = "config-dir"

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
	PodIP         string
	HostIP        string
	ImageDigest   string
	MaxWait       time.Duration
	SkipIfValid   bool
	CheckInterval time.Duration
	ReloadPIDFile string
	ReloadSignal  string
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

func addCollectorDirectoryFlags(fs *flag.FlagSet, cfg *CmdConfig, defaults enrollDefaults) {
	fs.StringVar(&cfg.EnrollConfigDir, collectorConfigDirFlag, defaults.ConfigDir, "Collector config directory")
	fs.StringVar(&cfg.EnrollCertDir, "cert-dir", defaults.CertDir, "Certificate directory")
	fs.StringVar(&cfg.EnrollCredsDir, "creds-dir", defaults.CredsDir, "Collector credentials directory")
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
			"output", collectorConfigDirFlag, "config-file", "cert-dir", "creds-dir",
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
	podIP := fs.String("pod-ip", envOrDefault(os.LookupEnv, "POD_IP", ""), "Kubernetes pod IP address (optional)")
	hostIP := fs.String("host-ip", envOrDefault(os.LookupEnv, "HOST_IP", ""), "Kubernetes host/node IP address (optional)")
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
	cc.PodIP = strings.TrimSpace(*podIP)
	cc.HostIP = strings.TrimSpace(*hostIP)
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
	podIP := fs.String("pod-ip", envOrDefault(os.LookupEnv, "POD_IP", ""), "Kubernetes pod IP address (optional)")
	hostIP := fs.String("host-ip", envOrDefault(os.LookupEnv, "HOST_IP", ""), "Kubernetes host/node IP address (optional)")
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
	cc.PodIP = strings.TrimSpace(*podIP)
	cc.HostIP = strings.TrimSpace(*hostIP)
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
