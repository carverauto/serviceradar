package main

import (
	"crypto/rand"
	"crypto/rsa"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/pem"
	"errors"
	"fmt"
	"log"
	"math/big"
	"net"
	"os"
	"path/filepath"
	"slices"
	"time"
)

const (
	defaultCertDir   = "/certs"
	defaultDaysValid = 3650
	defaultRootBits  = 4096
	defaultLeafBits  = 2048
)

var (
	errInvalidCertPEM                = errors.New("file does not contain a CERTIFICATE PEM block")
	errInvalidKeyPEM                 = errors.New("file does not contain an RSA private key PEM block")
	errIncompleteRootCA              = errors.New("incomplete Root CA: root.pem and root-key.pem must both be present or both be absent")
	errMissingRootCAWithExistingLeaf = errors.New("root CA files are missing while component certificates or keys already exist; restore root.pem and root-key.pem or clear the volume before regenerating")
	errRootKeyMismatch               = errors.New("root-key.pem does not match root.pem")
	errRootOutsideValidity           = errors.New("root.pem is expired or not yet valid")
	errRootNotCA                     = errors.New("root.pem is not a CA certificate authorized to sign certificates")
)

type certSpec struct {
	Component string
	CN        string
	DNSNames  []string
	IPAddrs   []string
}

func componentSpecs() []certSpec {
	return []certSpec{
		{
			Component: "core",
			CN:        "core.serviceradar",
			DNSNames:  []string{"core", "core.serviceradar", "core-elx", "serviceradar-core", "localhost"},
			IPAddrs:   []string{"127.0.0.1", "172.28.0.3"},
		},
		{
			Component: "nats",
			CN:        "nats.serviceradar",
			DNSNames:  []string{"nats", "nats.serviceradar", "serviceradar-nats", "localhost"},
			IPAddrs:   []string{"127.0.0.1", "172.28.0.4"},
		},
		{
			Component: "datasvc",
			CN:        "datasvc.serviceradar",
			DNSNames:  []string{"datasvc", "datasvc.serviceradar", "serviceradar-datasvc", "localhost"},
			IPAddrs:   []string{"127.0.0.1", "172.28.0.5"},
		},
		{
			Component: "log-collector",
			CN:        "log-collector.serviceradar",
			DNSNames:  []string{"log-collector", "serviceradar-log-collector", "localhost"},
			IPAddrs:   []string{"127.0.0.1", "172.28.0.7"},
		},
		{
			Component: "trapd",
			CN:        "trapd.serviceradar",
			DNSNames:  []string{"trapd", "serviceradar-trapd", "localhost"},
			IPAddrs:   []string{"127.0.0.1", "172.28.0.9"},
		},
		{
			Component: "agent",
			CN:        "agent.serviceradar",
			DNSNames:  []string{"agent", "agent.serviceradar", "agent-elx", "serviceradar-agent", "localhost"},
			IPAddrs:   []string{"127.0.0.1"},
		},
		{
			Component: "gateway",
			CN:        "agent-gateway.serviceradar",
			DNSNames:  []string{"gateway", "agent-gateway", "agent-gateway.serviceradar", "agent-gateway-t2", "serviceradar-agent-gateway", "localhost"},
			IPAddrs:   []string{"127.0.0.1"},
		},
		{
			Component: "web",
			CN:        "web.serviceradar",
			DNSNames:  []string{"web", "serviceradar-web-ng", "web-ng", "serviceradar-web", "localhost"},
			IPAddrs:   []string{"127.0.0.1"},
		},
	}
}

type generatorOptions struct {
	CertDir   string
	DaysValid int
	Force     bool
	RootBits  int
	LeafBits  int
}

func optionsFromEnv(lookup func(string) (string, bool)) generatorOptions {
	force, _ := lookup("FORCE_CERT_REGEN")
	return generatorOptions{
		CertDir:   defaultCertDir,
		DaysValid: defaultDaysValid,
		Force:     force == "true",
		RootBits:  defaultRootBits,
		LeafBits:  defaultLeafBits,
	}
}

func main() {
	opts := optionsFromEnv(os.LookupEnv)
	if err := run(opts); err != nil {
		log.Fatalf("cert-generator failed: %v", err)
	}
}

func run(opts generatorOptions) error {
	if err := os.MkdirAll(opts.CertDir, 0o755); err != nil {
		return fmt.Errorf("create cert dir %s: %w", opts.CertDir, err)
	}

	caCert, caKey, generated, err := ensureRootCA(opts)
	if err != nil {
		return err
	}

	for _, spec := range componentSpecs() {
		leafGenerated, err := ensureComponentCert(opts, caCert, caKey, spec)
		if err != nil {
			return fmt.Errorf("generate cert for %s: %w", spec.Component, err)
		}
		generated = generated || leafGenerated
	}

	if !generated {
		fmt.Println("All certificates already exist, nothing to generate")
		return nil
	}
	fmt.Println("Certificates generated successfully!")
	return nil
}

func fileExists(path string) bool {
	info, err := os.Stat(path)
	return err == nil && !info.IsDir()
}

func hasExistingComponentFiles(certDir string) bool {
	for _, spec := range componentSpecs() {
		if fileExists(filepath.Join(certDir, spec.Component+".pem")) ||
			fileExists(filepath.Join(certDir, spec.Component+"-key.pem")) {
			return true
		}
	}
	return false
}

func randomSerial() (*big.Int, error) {
	limit := new(big.Int).Lsh(big.NewInt(1), 128)
	return rand.Int(rand.Reader, limit)
}

func serviceRadarSubject(cn string) pkix.Name {
	return pkix.Name{
		Country:            []string{"US"},
		Province:           []string{"CA"},
		Locality:           []string{"San Francisco"},
		Organization:       []string{"ServiceRadar"},
		OrganizationalUnit: []string{"Docker"},
		CommonName:         cn,
	}
}

func ensureRootCA(opts generatorOptions) (*x509.Certificate, *rsa.PrivateKey, bool, error) {
	certPath := filepath.Join(opts.CertDir, "root.pem")
	keyPath := filepath.Join(opts.CertDir, "root-key.pem")

	certExists, keyExists := fileExists(certPath), fileExists(keyPath)
	if certExists != keyExists {
		return nil, nil, false, errIncompleteRootCA
	}
	if certExists {
		fmt.Println("Root CA already exists, skipping")
		cert, key, err := loadCertAndKey(certPath, keyPath)
		if err != nil {
			return nil, nil, false, err
		}
		if !key.PublicKey.Equal(cert.PublicKey) {
			return nil, nil, false, errRootKeyMismatch
		}
		if !canSignCertificates(cert) {
			return nil, nil, false, errRootNotCA
		}
		if !isCurrentlyValid(cert) {
			return nil, nil, false, errRootOutsideValidity
		}
		if err := restrictPrivateKey(keyPath); err != nil {
			return nil, nil, false, err
		}
		return cert, key, false, nil
	}

	if hasExistingComponentFiles(opts.CertDir) {
		return nil, nil, false, errMissingRootCAWithExistingLeaf
	}

	fmt.Println("Generating Root CA...")
	key, err := rsa.GenerateKey(rand.Reader, opts.RootBits)
	if err != nil {
		return nil, nil, false, fmt.Errorf("generate root CA key: %w", err)
	}

	serial, err := randomSerial()
	if err != nil {
		return nil, nil, false, fmt.Errorf("generate root CA serial: %w", err)
	}

	now := time.Now().UTC()
	tmpl := &x509.Certificate{
		SerialNumber:          serial,
		Subject:               serviceRadarSubject("ServiceRadar Root CA"),
		NotBefore:             now.Add(-5 * time.Minute),
		NotAfter:              now.Add(time.Duration(opts.DaysValid) * 24 * time.Hour),
		KeyUsage:              x509.KeyUsageCertSign | x509.KeyUsageCRLSign,
		BasicConstraintsValid: true,
		IsCA:                  true,
	}

	der, err := x509.CreateCertificate(rand.Reader, tmpl, tmpl, &key.PublicKey, key)
	if err != nil {
		return nil, nil, false, fmt.Errorf("create root CA cert: %w", err)
	}

	cert, err := x509.ParseCertificate(der)
	if err != nil {
		return nil, nil, false, fmt.Errorf("parse root CA cert: %w", err)
	}

	if err := writePEMFile(keyPath, "RSA PRIVATE KEY", x509.MarshalPKCS1PrivateKey(key), 0o600); err != nil {
		return nil, nil, false, err
	}
	if err := writePEMFile(certPath, "CERTIFICATE", der, 0o644); err != nil {
		return nil, nil, false, err
	}

	fmt.Println("Root CA generated successfully!")
	return cert, key, true, nil
}

// canSignCertificates accepts a CA without a key usage extension, which leaves
// its key unrestricted (RFC 5280, section 4.2.1.3).
func canSignCertificates(cert *x509.Certificate) bool {
	return cert.BasicConstraintsValid && cert.IsCA &&
		(cert.KeyUsage == 0 || cert.KeyUsage&x509.KeyUsageCertSign != 0)
}

func loadCertAndKey(certPath, keyPath string) (*x509.Certificate, *rsa.PrivateKey, error) {
	certRaw, err := os.ReadFile(certPath)
	if err != nil {
		return nil, nil, fmt.Errorf("read %s: %w", certPath, err)
	}
	certBlock, _ := pem.Decode(certRaw)
	if certBlock == nil || certBlock.Type != "CERTIFICATE" {
		return nil, nil, fmt.Errorf("%s: %w", certPath, errInvalidCertPEM)
	}
	cert, err := x509.ParseCertificate(certBlock.Bytes)
	if err != nil {
		return nil, nil, fmt.Errorf("parse %s: %w", certPath, err)
	}

	keyRaw, err := os.ReadFile(keyPath)
	if err != nil {
		return nil, nil, fmt.Errorf("read %s: %w", keyPath, err)
	}
	keyBlock, _ := pem.Decode(keyRaw)
	if keyBlock == nil {
		return nil, nil, fmt.Errorf("%s: %w", keyPath, errInvalidKeyPEM)
	}
	if key, err := x509.ParsePKCS1PrivateKey(keyBlock.Bytes); err == nil {
		return cert, key, nil
	}
	parsed, err := x509.ParsePKCS8PrivateKey(keyBlock.Bytes)
	if err != nil {
		return nil, nil, fmt.Errorf("parse %s: %w", keyPath, err)
	}
	rsaKey, ok := parsed.(*rsa.PrivateKey)
	if !ok {
		return nil, nil, fmt.Errorf("%s: %w", keyPath, errInvalidKeyPEM)
	}
	return cert, rsaKey, nil
}

func isCurrentlyValid(cert *x509.Certificate) bool {
	now := time.Now()
	return !now.Before(cert.NotBefore) && !now.After(cert.NotAfter)
}

func hasComponentIdentity(cert *x509.Certificate, spec certSpec) bool {
	if cert.Subject.CommonName != spec.CN {
		return false
	}
	for _, name := range spec.DNSNames {
		if !slices.Contains(cert.DNSNames, name) {
			return false
		}
	}
	for _, ip := range spec.IPAddrs {
		if !slices.ContainsFunc(cert.IPAddresses, net.ParseIP(ip).Equal) {
			return false
		}
	}
	return true
}

func leafIsValid(certPath, keyPath string, caCert *x509.Certificate, spec certSpec) bool {
	cert, key, err := loadCertAndKey(certPath, keyPath)
	if err != nil {
		return false
	}
	return key.PublicKey.Equal(cert.PublicKey) &&
		cert.CheckSignatureFrom(caCert) == nil &&
		isCurrentlyValid(cert) &&
		hasComponentIdentity(cert, spec)
}

func ensureComponentCert(
	opts generatorOptions,
	caCert *x509.Certificate,
	caKey *rsa.PrivateKey,
	spec certSpec,
) (bool, error) {
	certPath := filepath.Join(opts.CertDir, spec.Component+".pem")
	keyPath := filepath.Join(opts.CertDir, spec.Component+"-key.pem")

	if !opts.Force && leafIsValid(certPath, keyPath, caCert, spec) {
		fmt.Printf("Certificate for %s already exists, skipping\n", spec.Component)
		return false, restrictPrivateKey(keyPath)
	}

	fmt.Printf("Generating certificate for %s...\n", spec.Component)
	key, err := rsa.GenerateKey(rand.Reader, opts.LeafBits)
	if err != nil {
		return false, fmt.Errorf("generate key: %w", err)
	}

	serial, err := randomSerial()
	if err != nil {
		return false, fmt.Errorf("generate serial: %w", err)
	}

	ips := make([]net.IP, 0, len(spec.IPAddrs))
	for _, rawIP := range spec.IPAddrs {
		if ip := net.ParseIP(rawIP); ip != nil {
			ips = append(ips, ip)
		}
	}

	now := time.Now().UTC()
	tmpl := &x509.Certificate{
		SerialNumber:          serial,
		Subject:               serviceRadarSubject(spec.CN),
		NotBefore:             now.Add(-5 * time.Minute),
		NotAfter:              now.Add(time.Duration(opts.DaysValid) * 24 * time.Hour),
		KeyUsage:              x509.KeyUsageKeyEncipherment | x509.KeyUsageDataEncipherment | x509.KeyUsageDigitalSignature,
		ExtKeyUsage:           []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth, x509.ExtKeyUsageClientAuth},
		BasicConstraintsValid: true,
		DNSNames:              spec.DNSNames,
		IPAddresses:           ips,
	}

	der, err := x509.CreateCertificate(rand.Reader, tmpl, caCert, &key.PublicKey, caKey)
	if err != nil {
		return false, fmt.Errorf("sign certificate: %w", err)
	}

	if err := writePEMFile(keyPath, "RSA PRIVATE KEY", x509.MarshalPKCS1PrivateKey(key), 0o600); err != nil {
		return false, err
	}
	return true, writePEMFile(certPath, "CERTIFICATE", der, 0o644)
}

func restrictPrivateKey(path string) error {
	info, err := os.Stat(path)
	if err != nil {
		return fmt.Errorf("stat %s: %w", path, err)
	}
	if info.Mode().Perm()&0o077 == 0 {
		return nil
	}
	if err := os.Chmod(path, 0o600); err != nil {
		return fmt.Errorf("chmod %s: %w", path, err)
	}
	return nil
}

func writePEMFile(dest, blockType string, der []byte, mode os.FileMode) error {
	encoded := pem.EncodeToMemory(&pem.Block{Type: blockType, Bytes: der})
	tmp := dest + ".tmp"
	if err := os.WriteFile(tmp, encoded, mode); err != nil {
		return fmt.Errorf("write %s: %w", tmp, err)
	}
	if err := os.Chmod(tmp, mode); err != nil {
		_ = os.Remove(tmp)
		return fmt.Errorf("chmod %s: %w", tmp, err)
	}
	if err := os.Rename(tmp, dest); err != nil {
		_ = os.Remove(tmp)
		return fmt.Errorf("rename %s -> %s: %w", tmp, dest, err)
	}
	return nil
}
