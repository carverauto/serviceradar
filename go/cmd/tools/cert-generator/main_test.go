package main

import (
	"crypto/rand"
	"crypto/rsa"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/pem"
	"errors"
	"math/big"
	"net"
	"os"
	"path/filepath"
	"slices"
	"testing"
	"time"
)

type legacyIdentity struct {
	component string
	cn        string
	dns       []string
	ips       []string
}

// legacyIdentities is the leaf set emitted by docker/compose/entrypoint-certs.sh,
// the openssl script this generator replaces, plus the core, nats, datasvc,
// agent and agent-gateway .serviceradar DNS names that TLS clients configure as
// server_name.
func legacyIdentities() []legacyIdentity {
	return []legacyIdentity{
		{"core", "core.serviceradar", []string{"core", "core.serviceradar", "core-elx", "serviceradar-core", "localhost"}, []string{"127.0.0.1", "172.28.0.3"}},
		{"nats", "nats.serviceradar", []string{"nats", "nats.serviceradar", "serviceradar-nats", "localhost"}, []string{"127.0.0.1", "172.28.0.4"}},
		{"datasvc", "datasvc.serviceradar", []string{"datasvc", "datasvc.serviceradar", "serviceradar-datasvc", "localhost"}, []string{"127.0.0.1", "172.28.0.5"}},
		{"log-collector", "log-collector.serviceradar", []string{"log-collector", "serviceradar-log-collector", "localhost"}, []string{"127.0.0.1", "172.28.0.7"}},
		{"trapd", "trapd.serviceradar", []string{"trapd", "serviceradar-trapd", "localhost"}, []string{"127.0.0.1", "172.28.0.9"}},
		{"agent", "agent.serviceradar", []string{"agent", "agent.serviceradar", "agent-elx", "serviceradar-agent", "localhost"}, []string{"127.0.0.1"}},
		{"gateway", "agent-gateway.serviceradar", []string{"gateway", "agent-gateway", "agent-gateway.serviceradar", "agent-gateway-t2", "serviceradar-agent-gateway", "localhost"}, []string{"127.0.0.1"}},
		{"web", "web.serviceradar", []string{"web", "serviceradar-web-ng", "web-ng", "serviceradar-web", "localhost"}, []string{"127.0.0.1"}},
	}
}

func testOptions(dir string) generatorOptions {
	return generatorOptions{CertDir: dir, DaysValid: 365, RootBits: 2048, LeafBits: 2048}
}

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

func requireIdentity(t *testing.T, cert *x509.Certificate, want legacyIdentity) {
	t.Helper()
	if cert.Subject.CommonName != want.cn {
		t.Fatalf("%s: expected CN %q, got %q", want.component, want.cn, cert.Subject.CommonName)
	}
	if !slices.Equal(cert.DNSNames, want.dns) {
		t.Fatalf("%s: expected DNS SANs %v, got %v", want.component, want.dns, cert.DNSNames)
	}
	gotIPs := make([]string, 0, len(cert.IPAddresses))
	for _, ip := range cert.IPAddresses {
		gotIPs = append(gotIPs, ip.String())
	}
	if !slices.Equal(gotIPs, want.ips) {
		t.Fatalf("%s: expected IP SANs %v, got %v", want.component, want.ips, gotIPs)
	}
}

func requireFileModes(t *testing.T, dir string) {
	t.Helper()
	identities := legacyIdentities()
	components := make([]string, 1, 1+len(identities))
	components[0] = "root"
	for _, identity := range identities {
		components = append(components, identity.component)
	}
	for _, component := range components {
		for name, want := range map[string]os.FileMode{component + "-key.pem": 0o600, component + ".pem": 0o644} {
			info, err := os.Stat(filepath.Join(dir, name))
			if err != nil {
				t.Fatal(err)
			}
			if got := info.Mode().Perm(); got != want {
				t.Fatalf("%s mode = %v, want %v", name, got, want)
			}
		}
	}
}

func TestCertGeneratorCreatesValidChainedCertificatesIdempotently(t *testing.T) {
	t.Parallel()

	dir := t.TempDir()
	opts := testOptions(dir)

	if err := run(opts); err != nil {
		t.Fatalf("first run failed: %v", err)
	}

	requireFileModes(t, dir)

	rootCert := readCert(t, filepath.Join(dir, "root.pem"))
	if !rootCert.IsCA {
		t.Fatal("root.pem must be a CA certificate")
	}
	pool := x509.NewCertPool()
	pool.AddCert(rootCert)

	serials := map[string]string{}
	for _, want := range legacyIdentities() {
		cert := readCert(t, filepath.Join(dir, want.component+".pem"))
		requireIdentity(t, cert, want)
		for _, usage := range []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth, x509.ExtKeyUsageClientAuth} {
			if _, err := cert.Verify(x509.VerifyOptions{
				Roots:     pool,
				DNSName:   want.dns[0],
				KeyUsages: []x509.ExtKeyUsage{usage},
			}); err != nil {
				t.Fatalf("%s failed verification for usage %v: %v", want.component, usage, err)
			}
		}
		serials[want.component] = cert.SerialNumber.String()
	}

	// entrypoint-certs.sh, which this generator replaces, created every key with mode 0644.
	if err := os.Chmod(filepath.Join(dir, "root-key.pem"), 0o644); err != nil {
		t.Fatal(err)
	}
	for _, identity := range legacyIdentities() {
		if err := os.Chmod(filepath.Join(dir, identity.component+"-key.pem"), 0o644); err != nil {
			t.Fatal(err)
		}
	}

	// Second run without FORCE_CERT_REGEN must leave existing certificates untouched.
	if err := run(opts); err != nil {
		t.Fatalf("second run failed: %v", err)
	}
	requireFileModes(t, dir)
	for _, want := range legacyIdentities() {
		cert := readCert(t, filepath.Join(dir, want.component+".pem"))
		if cert.SerialNumber.String() != serials[want.component] {
			t.Fatalf("%s was regenerated unexpectedly without FORCE_CERT_REGEN", want.component)
		}
	}

	// With Force=true, leaf certificates rotate while the existing Root CA is preserved.
	opts.Force = true
	if err := run(opts); err != nil {
		t.Fatalf("forced run failed: %v", err)
	}
	requireFileModes(t, dir)
	rootAfter := readCert(t, filepath.Join(dir, "root.pem"))
	if rootAfter.SerialNumber.Cmp(rootCert.SerialNumber) != 0 {
		t.Fatal("expected Root CA to be preserved during forced leaf regeneration")
	}
	coreAfter := readCert(t, filepath.Join(dir, "core.pem"))
	if coreAfter.SerialNumber.String() == serials["core"] {
		t.Fatal("expected core.pem to be regenerated when Force=true")
	}
}

func TestCertGeneratorRefusesIncompleteRootCA(t *testing.T) {
	t.Parallel()

	dir := t.TempDir()
	if err := run(testOptions(dir)); err != nil {
		t.Fatalf("first run failed: %v", err)
	}
	rootBefore, err := os.ReadFile(filepath.Join(dir, "root.pem"))
	if err != nil {
		t.Fatal(err)
	}
	if err := os.Remove(filepath.Join(dir, "root-key.pem")); err != nil {
		t.Fatal(err)
	}
	if err := os.Remove(filepath.Join(dir, "web.pem")); err != nil {
		t.Fatal(err)
	}

	if err := run(testOptions(dir)); !errors.Is(err, errIncompleteRootCA) {
		t.Fatalf("expected errIncompleteRootCA, got %v", err)
	}
	rootAfter, err := os.ReadFile(filepath.Join(dir, "root.pem"))
	if err != nil {
		t.Fatal(err)
	}
	if string(rootAfter) != string(rootBefore) {
		t.Fatal("root.pem must not be replaced when root-key.pem is missing")
	}
}

func writeRestoredRoot(t *testing.T, dir string, isCA bool, usage x509.KeyUsage) {
	t.Helper()
	key, err := rsa.GenerateKey(rand.Reader, 2048)
	if err != nil {
		t.Fatal(err)
	}
	tmpl := &x509.Certificate{
		SerialNumber:          big.NewInt(1),
		NotBefore:             time.Now().Add(-time.Hour),
		NotAfter:              time.Now().Add(time.Hour),
		KeyUsage:              usage,
		BasicConstraintsValid: true,
		IsCA:                  isCA,
	}
	der, err := x509.CreateCertificate(rand.Reader, tmpl, tmpl, &key.PublicKey, key)
	if err != nil {
		t.Fatal(err)
	}
	for name, block := range map[string]*pem.Block{
		"root.pem":     {Type: "CERTIFICATE", Bytes: der},
		"root-key.pem": {Type: "RSA PRIVATE KEY", Bytes: x509.MarshalPKCS1PrivateKey(key)},
	} {
		if err := os.WriteFile(filepath.Join(dir, name), pem.EncodeToMemory(block), 0o600); err != nil {
			t.Fatal(err)
		}
	}
}

func TestCertGeneratorRefusesRestoredRootThatCannotSign(t *testing.T) {
	t.Parallel()

	for name, root := range map[string]struct {
		isCA  bool
		usage x509.KeyUsage
	}{
		"service certificate":        {false, x509.KeyUsageDigitalSignature},
		"CA without signing allowed": {true, x509.KeyUsageCRLSign},
	} {
		t.Run(name, func(t *testing.T) {
			t.Parallel()

			dir := t.TempDir()
			if err := run(testOptions(dir)); err != nil {
				t.Fatalf("first run failed: %v", err)
			}
			coreBefore := readCert(t, filepath.Join(dir, "core.pem"))
			writeRestoredRoot(t, dir, root.isCA, root.usage)

			if err := run(testOptions(dir)); !errors.Is(err, errRootNotCA) {
				t.Fatalf("expected errRootNotCA, got %v", err)
			}
			if !readCert(t, filepath.Join(dir, "core.pem")).Equal(coreBefore) {
				t.Fatal("leaf certificates must not be replaced when the restored root cannot sign")
			}
		})
	}
}

func TestCertGeneratorAcceptsRestoredRootWithoutKeyUsage(t *testing.T) {
	t.Parallel()

	dir := t.TempDir()
	writeRestoredRoot(t, dir, true, 0)
	if err := run(testOptions(dir)); err != nil {
		t.Fatalf("run failed: %v", err)
	}

	pool := x509.NewCertPool()
	pool.AddCert(readCert(t, filepath.Join(dir, "root.pem")))
	if _, err := readCert(t, filepath.Join(dir, "core.pem")).Verify(x509.VerifyOptions{Roots: pool, DNSName: "core"}); err != nil {
		t.Fatalf("leaf does not chain to the restored root: %v", err)
	}
}

func TestCertGeneratorRefusesMissingRootCAWhenLeavesExist(t *testing.T) {
	t.Parallel()

	dir := t.TempDir()
	if err := run(testOptions(dir)); err != nil {
		t.Fatalf("first run failed: %v", err)
	}
	coreBefore, err := os.ReadFile(filepath.Join(dir, "core.pem"))
	if err != nil {
		t.Fatal(err)
	}
	if err := os.Remove(filepath.Join(dir, "root.pem")); err != nil {
		t.Fatal(err)
	}
	if err := os.Remove(filepath.Join(dir, "root-key.pem")); err != nil {
		t.Fatal(err)
	}

	if err := run(testOptions(dir)); !errors.Is(err, errMissingRootCAWithExistingLeaf) {
		t.Fatalf("expected errMissingRootCAWithExistingLeaf, got %v", err)
	}
	if _, err := os.Stat(filepath.Join(dir, "root.pem")); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("root.pem must not be created when leaves already exist, stat err=%v", err)
	}
	coreAfter, err := os.ReadFile(filepath.Join(dir, "core.pem"))
	if err != nil {
		t.Fatal(err)
	}
	if string(coreAfter) != string(coreBefore) {
		t.Fatal("existing leaf certificates must not be overwritten when root CA pair is missing")
	}
}

func TestCertGeneratorReplacesLeafWithMissingOrMismatchedKey(t *testing.T) {
	t.Parallel()

	dir := t.TempDir()
	if err := run(testOptions(dir)); err != nil {
		t.Fatalf("first run failed: %v", err)
	}
	coreBefore := readCert(t, filepath.Join(dir, "core.pem"))
	natsBefore := readCert(t, filepath.Join(dir, "nats.pem"))

	if err := os.Remove(filepath.Join(dir, "core-key.pem")); err != nil {
		t.Fatal(err)
	}
	trapdKey, err := os.ReadFile(filepath.Join(dir, "trapd-key.pem"))
	if err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(dir, "nats-key.pem"), trapdKey, 0o600); err != nil {
		t.Fatal(err)
	}

	if err := run(testOptions(dir)); err != nil {
		t.Fatalf("repair run failed: %v", err)
	}

	for name, before := range map[string]*x509.Certificate{"core": coreBefore, "nats": natsBefore} {
		after := readCert(t, filepath.Join(dir, name+".pem"))
		if after.SerialNumber.Cmp(before.SerialNumber) == 0 {
			t.Fatalf("%s.pem must be regenerated when its key is missing or mismatched", name)
		}
		if _, err := tls.LoadX509KeyPair(filepath.Join(dir, name+".pem"), filepath.Join(dir, name+"-key.pem")); err != nil {
			t.Fatalf("%s certificate and key do not form a pair: %v", name, err)
		}
	}
}

func TestCertGeneratorReplacesLeafWithWrongIdentity(t *testing.T) {
	t.Parallel()

	dir := t.TempDir()
	if err := run(testOptions(dir)); err != nil {
		t.Fatalf("first run failed: %v", err)
	}

	for suffix, mode := range map[string]os.FileMode{".pem": 0o644, "-key.pem": 0o600} {
		raw, err := os.ReadFile(filepath.Join(dir, "trapd"+suffix))
		if err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(filepath.Join(dir, "core"+suffix), raw, mode); err != nil {
			t.Fatal(err)
		}
	}

	root, err := tls.LoadX509KeyPair(filepath.Join(dir, "root.pem"), filepath.Join(dir, "root-key.pem"))
	if err != nil {
		t.Fatal(err)
	}
	nats, err := tls.LoadX509KeyPair(filepath.Join(dir, "nats.pem"), filepath.Join(dir, "nats-key.pem"))
	if err != nil {
		t.Fatal(err)
	}
	legacyNATS := &x509.Certificate{
		SerialNumber: big.NewInt(2),
		Subject:      pkix.Name{CommonName: "nats.serviceradar"},
		DNSNames:     []string{"nats", "serviceradar-nats", "localhost"},
		IPAddresses:  []net.IP{net.ParseIP("127.0.0.1"), net.ParseIP("172.28.0.4")},
		NotBefore:    time.Now().Add(-time.Hour),
		NotAfter:     time.Now().Add(time.Hour),
	}
	der, err := x509.CreateCertificate(rand.Reader, legacyNATS, root.Leaf, nats.Leaf.PublicKey, root.PrivateKey)
	if err != nil {
		t.Fatal(err)
	}
	encoded := pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: der})
	if err := os.WriteFile(filepath.Join(dir, "nats.pem"), encoded, 0o644); err != nil {
		t.Fatal(err)
	}

	if err := run(testOptions(dir)); err != nil {
		t.Fatalf("repair run failed: %v", err)
	}
	for _, want := range legacyIdentities() {
		pair, err := tls.LoadX509KeyPair(filepath.Join(dir, want.component+".pem"), filepath.Join(dir, want.component+"-key.pem"))
		if err != nil {
			t.Fatalf("%s certificate and key do not form a pair: %v", want.component, err)
		}
		requireIdentity(t, pair.Leaf, want)
	}
}

func reissueWithValidity(t *testing.T, dir, component string, notBefore, notAfter time.Time) {
	t.Helper()
	root, err := tls.LoadX509KeyPair(filepath.Join(dir, "root.pem"), filepath.Join(dir, "root-key.pem"))
	if err != nil {
		t.Fatal(err)
	}
	certPath := filepath.Join(dir, component+".pem")
	cert := readCert(t, certPath)
	cert.NotBefore, cert.NotAfter = notBefore, notAfter
	der, err := x509.CreateCertificate(rand.Reader, cert, root.Leaf, cert.PublicKey, root.PrivateKey)
	if err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(certPath, pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: der}), 0o644); err != nil {
		t.Fatal(err)
	}
}

func TestCertGeneratorReplacesLeafOutsideValidity(t *testing.T) {
	t.Parallel()

	dir := t.TempDir()
	if err := run(testOptions(dir)); err != nil {
		t.Fatalf("first run failed: %v", err)
	}
	now := time.Now()
	reissueWithValidity(t, dir, "core", now.Add(-2*time.Hour), now.Add(-time.Hour))
	reissueWithValidity(t, dir, "nats", now.Add(time.Hour), now.Add(2*time.Hour))

	if err := run(testOptions(dir)); err != nil {
		t.Fatalf("repair run failed: %v", err)
	}
	pool := x509.NewCertPool()
	pool.AddCert(readCert(t, filepath.Join(dir, "root.pem")))
	for _, component := range []string{"core", "nats"} {
		cert := readCert(t, filepath.Join(dir, component+".pem"))
		if _, err := cert.Verify(x509.VerifyOptions{Roots: pool, DNSName: component}); err != nil {
			t.Fatalf("%s was not replaced with a usable certificate: %v", component, err)
		}
	}
}

func TestCertGeneratorRefusesRootOutsideValidity(t *testing.T) {
	t.Parallel()

	source := t.TempDir()
	if err := run(testOptions(source)); err != nil {
		t.Fatalf("first run failed: %v", err)
	}
	now := time.Now()
	for name, window := range map[string][2]time.Time{
		"expired":       {now.Add(-2 * time.Hour), now.Add(-time.Hour)},
		"not yet valid": {now.Add(time.Hour), now.Add(2 * time.Hour)},
	} {
		t.Run(name, func(t *testing.T) {
			dir := t.TempDir()
			if err := os.CopyFS(dir, os.DirFS(source)); err != nil {
				t.Fatal(err)
			}
			reissueWithValidity(t, dir, "root", window[0], window[1])
			rootBefore := readCert(t, filepath.Join(dir, "root.pem"))
			coreBefore := readCert(t, filepath.Join(dir, "core.pem"))

			if err := run(testOptions(dir)); !errors.Is(err, errRootOutsideValidity) {
				t.Fatalf("expected errRootOutsideValidity, got %v", err)
			}
			if !readCert(t, filepath.Join(dir, "root.pem")).Equal(rootBefore) ||
				!readCert(t, filepath.Join(dir, "core.pem")).Equal(coreBefore) {
				t.Fatal("certificates must not be replaced when the root is outside its validity period")
			}
		})
	}
}

func TestOptionsFromEnvRequiresExactTrue(t *testing.T) {
	t.Parallel()

	for _, tc := range []struct {
		value string
		want  bool
	}{{"true", true}, {"TRUE", false}, {"True", false}, {" true", false}, {"1", false}} {
		value, want := tc.value, tc.want
		got := optionsFromEnv(func(key string) (string, bool) {
			if key == "FORCE_CERT_REGEN" {
				return value, true
			}
			return "", false
		})
		if got.Force != want {
			t.Fatalf("FORCE_CERT_REGEN=%q: expected Force=%v, got %v", value, want, got.Force)
		}
		if got.CertDir != "/certs" || got.DaysValid != 3650 {
			t.Fatalf("unexpected fixed options: %+v", got)
		}
	}
}
