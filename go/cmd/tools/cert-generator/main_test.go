package main

import (
	"crypto/x509"
	"encoding/pem"
	"os"
	"path/filepath"
	"testing"
)

func readCert(t *testing.T, path string) *x509.Certificate {
	t.Helper()
	raw, err := os.ReadFile(path)
	if err != nil {
		t.Fatalf("read %s: %v", path, err)
	}
	block, _ := pem.Decode(raw)
	if block == nil {
		t.Fatalf("%s: no PEM block", path)
	}
	cert, err := x509.ParseCertificate(block.Bytes)
	if err != nil {
		t.Fatalf("parse %s: %v", path, err)
	}
	return cert
}

func TestCertGeneratorCreatesValidChainedCertificatesIdempotently(t *testing.T) {
	t.Parallel()

	dir := t.TempDir()
	opts := generatorOptions{
		CertDir:   dir,
		DaysValid: 365,
		Force:     false,
		RootBits:  2048,
		LeafBits:  2048,
	}

	if err := run(opts); err != nil {
		t.Fatalf("first run failed: %v", err)
	}

	rootCert := readCert(t, filepath.Join(dir, "root.pem"))
	if !rootCert.IsCA {
		t.Fatal("root.pem must be a CA certificate")
	}
	pool := x509.NewCertPool()
	pool.AddCert(rootCert)

	serials := map[string]string{}
	for _, spec := range componentSpecs {
		cert := readCert(t, filepath.Join(dir, spec.Component+".pem"))
		if cert.Subject.CommonName != spec.CN {
			t.Fatalf("%s: expected CN %q, got %q", spec.Component, spec.CN, cert.Subject.CommonName)
		}
		for _, usage := range []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth, x509.ExtKeyUsageClientAuth} {
			if _, err := cert.Verify(x509.VerifyOptions{
				Roots:     pool,
				DNSName:   spec.DNSNames[0],
				KeyUsages: []x509.ExtKeyUsage{usage},
			}); err != nil {
				t.Fatalf("%s failed verification for usage %v: %v", spec.Component, usage, err)
			}
		}
		serials[spec.Component] = cert.SerialNumber.String()
	}

	// Second run without FORCE_CERT_REGEN must leave existing certificates untouched.
	if err := run(opts); err != nil {
		t.Fatalf("second run failed: %v", err)
	}
	for _, spec := range componentSpecs {
		cert := readCert(t, filepath.Join(dir, spec.Component+".pem"))
		if cert.SerialNumber.String() != serials[spec.Component] {
			t.Fatalf("%s was regenerated unexpectedly without FORCE_CERT_REGEN", spec.Component)
		}
	}

	// With Force=true, leaf certificates rotate while the existing Root CA is preserved.
	opts.Force = true
	if err := run(opts); err != nil {
		t.Fatalf("forced run failed: %v", err)
	}
	rootAfter := readCert(t, filepath.Join(dir, "root.pem"))
	if rootAfter.SerialNumber.Cmp(rootCert.SerialNumber) != 0 {
		t.Fatal("expected Root CA to be preserved during forced leaf regeneration")
	}
	coreAfter := readCert(t, filepath.Join(dir, "core.pem"))
	if coreAfter.SerialNumber.String() == serials["core"] {
		t.Fatal("expected core.pem to be regenerated when Force=true")
	}
}
