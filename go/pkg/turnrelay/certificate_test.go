package turnrelay

import (
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/x509"
	"encoding/pem"
	"math/big"
	"os"
	"path/filepath"
	"testing"
	"time"

	"github.com/stretchr/testify/require"
)

// testKeyPair writes a new self-signed certificate for the test realm.
func testKeyPair(t *testing.T, dir string) (certFile, keyFile string) {
	t.Helper()

	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	require.NoError(t, err)

	template := &x509.Certificate{
		SerialNumber: big.NewInt(1), DNSNames: []string{testRealm},
		NotBefore: time.Now().Add(-time.Hour), NotAfter: time.Now().Add(time.Hour),
		IsCA: true, BasicConstraintsValid: true,
	}
	certDER, err := x509.CreateCertificate(rand.Reader, template, template, &key.PublicKey, key)
	require.NoError(t, err)
	keyDER, err := x509.MarshalPKCS8PrivateKey(key)
	require.NoError(t, err)

	certFile, keyFile = filepath.Join(dir, "tls.crt"), filepath.Join(dir, "tls.key")
	require.NoError(t, os.WriteFile(certFile, pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: certDER}), 0o600))
	require.NoError(t, os.WriteFile(keyFile, pem.EncodeToMemory(&pem.Block{Type: "PRIVATE KEY", Bytes: keyDER}), 0o600))

	return certFile, keyFile
}

func testRoots(t *testing.T, certFile string) *x509.CertPool {
	t.Helper()

	contents, err := os.ReadFile(certFile)
	require.NoError(t, err)

	roots := x509.NewCertPool()
	require.True(t, roots.AppendCertsFromPEM(contents))

	return roots
}

func TestCertificateReload(t *testing.T) {
	dir := t.TempDir()
	certFile, keyFile := testKeyPair(t, dir)
	served := &certificate{certFile: certFile, keyFile: keyFile, log: discardLog()}
	require.NoError(t, served.reload())

	current := func() []byte {
		pair, err := served.config().GetCertificate(nil)
		require.NoError(t, err)

		return pair.Certificate[0]
	}
	first := current()

	require.NoError(t, os.WriteFile(keyFile, []byte("half written"), 0o600))
	require.Error(t, served.reload())
	require.Equal(t, first, current(), "a broken renewal keeps the old certificate")

	testKeyPair(t, dir)
	require.NoError(t, served.reload())
	require.NotEqual(t, first, current())
}
