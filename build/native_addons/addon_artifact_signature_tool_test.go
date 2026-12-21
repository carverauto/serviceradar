package main

import (
	"bytes"
	"crypto/ed25519"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"encoding/pem"
	"errors"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"
)

// newKeyEnv generates a throwaway ed25519 keypair and sets the release key env
// vars the tool reads, returning the private seed + the hex public key.
func newKeyEnv(t *testing.T) (priv ed25519.PrivateKey, pubHex string) {
	t.Helper()
	pub, p, err := ed25519.GenerateKey(nil)
	if err != nil {
		t.Fatalf("GenerateKey: %v", err)
	}
	pubHex = hex.EncodeToString(pub)
	t.Setenv(privateKeyEnv, hex.EncodeToString(p.Seed()))
	t.Setenv(publicKeyEnv, pubHex)
	return p, pubHex
}

func writeFile(t *testing.T, name string, data []byte) string {
	t.Helper()
	path := filepath.Join(t.TempDir(), name)
	if err := os.WriteFile(path, data, 0o600); err != nil {
		t.Fatalf("write %s: %v", name, err)
	}
	return path
}

func TestSignVerifyRoundTripMatchesAgentContract(t *testing.T) {
	priv, _ := newKeyEnv(t)
	artifact := []byte("per-arch netprobe tarball bytes \x00\x01\x02")
	artifactPath := writeFile(t, "artifact.tar.gz", artifact)

	var out bytes.Buffer
	if err := runSign([]string{"--artifact", artifactPath}, &out); err != nil {
		t.Fatalf("sign: %v", err)
	}
	sig := strings.TrimSpace(out.String())

	// The signature must be a 64-byte ed25519 signature, hex-encoded.
	rawSig, err := hex.DecodeString(sig)
	if err != nil {
		t.Fatalf("signature is not hex: %v", err)
	}
	if len(rawSig) != ed25519.SignatureSize {
		t.Fatalf("signature length = %d, want %d", len(rawSig), ed25519.SignatureSize)
	}

	// Exactly the agent's check: ed25519.Verify(releasePublicKey, rawBytes, sig).
	if !ed25519.Verify(priv.Public().(ed25519.PublicKey), artifact, rawSig) {
		t.Fatal("agent-equivalent ed25519.Verify rejected the signature")
	}

	// And the tool's own verify accepts it (hex).
	if err := runVerify([]string{"--artifact", artifactPath, "--signature", sig}); err != nil {
		t.Fatalf("verify(hex): %v", err)
	}

	// The agent also accepts base64; the tool must too.
	b64 := base64.StdEncoding.EncodeToString(rawSig)
	if err := runVerify([]string{"--artifact", artifactPath, "--signature", b64}); err != nil {
		t.Fatalf("verify(base64): %v", err)
	}
}

func TestVerifyRejectsTamperAndWrongKey(t *testing.T) {
	newKeyEnv(t)
	artifactPath := writeFile(t, "a.bin", bytes.Repeat([]byte{0xab}, 256))
	var out bytes.Buffer
	if err := runSign([]string{"--artifact", artifactPath}, &out); err != nil {
		t.Fatalf("sign: %v", err)
	}
	sig := strings.TrimSpace(out.String())

	tampered := writeFile(t, "tampered.bin", append(bytes.Repeat([]byte{0xab}, 255), 0x00))
	if err := runVerify([]string{"--artifact", tampered, "--signature", sig}); err == nil {
		t.Fatal("verify accepted a tampered artifact")
	}

	// Different public key must reject the signature.
	otherPub, _, _ := ed25519.GenerateKey(nil)
	t.Setenv(publicKeyEnv, hex.EncodeToString(otherPub))
	if err := runVerify([]string{"--artifact", artifactPath, "--signature", sig}); err == nil {
		t.Fatal("verify accepted a signature under the wrong key")
	}
}

func TestPrivateKeyAcceptsSeedAndFullKey(t *testing.T) {
	pub, priv, _ := ed25519.GenerateKey(nil)

	t.Setenv(privateKeyEnv, hex.EncodeToString(priv.Seed()))
	fromSeed, err := privateKey()
	if err != nil {
		t.Fatalf("seed key: %v", err)
	}
	t.Setenv(privateKeyEnv, hex.EncodeToString(priv))
	fromFull, err := privateKey()
	if err != nil {
		t.Fatalf("full key: %v", err)
	}
	if !fromSeed.Equal(fromFull) || !fromFull.Public().(ed25519.PublicKey).Equal(pub) {
		t.Fatal("seed and full key did not resolve to the same keypair")
	}
}

func TestPublicKeyDerivesFromPrivateWhenUnset(t *testing.T) {
	pub, priv, _ := ed25519.GenerateKey(nil)
	t.Setenv(privateKeyEnv, hex.EncodeToString(priv.Seed()))
	os.Unsetenv(publicKeyEnv)

	var out bytes.Buffer
	if err := runPublicKey(&out); err != nil {
		t.Fatalf("public-key: %v", err)
	}
	if got := strings.TrimSpace(out.String()); got != hex.EncodeToString(pub) {
		t.Fatalf("derived public key = %s, want %s", got, hex.EncodeToString(pub))
	}
}

func TestSignFailsWhenKeyUnset(t *testing.T) {
	os.Unsetenv(privateKeyEnv)
	artifactPath := writeFile(t, "a.bin", []byte("x"))
	if err := runSign([]string{"--artifact", artifactPath}, &bytes.Buffer{}); err == nil {
		t.Fatal("sign succeeded without a private key")
	}
}

func TestDecodeKeyOrSignatureEncodings(t *testing.T) {
	want := bytes.Repeat([]byte{0x5a}, 32)
	for name, encoded := range map[string]string{
		"hex":     hex.EncodeToString(want),
		"std-b64": base64.StdEncoding.EncodeToString(want),
		"rawstd":  base64.RawStdEncoding.EncodeToString(want),
		"url-b64": base64.URLEncoding.EncodeToString(want),
		"rawurl":  base64.RawURLEncoding.EncodeToString(want),
	} {
		got, err := decodeKeyOrSignature(encoded)
		if err != nil || !bytes.Equal(got, want) {
			t.Fatalf("%s: decode = %x, %v", name, got, err)
		}
	}
	if _, err := decodeKeyOrSignature("not valid!!"); err == nil {
		t.Fatal("expected error for invalid encoding")
	}
}

type fakeTransit struct {
	srv      *httptest.Server
	caPath   string
	keyType  string
	pubValue string
	requests atomic.Int32
}

func startFakeTransitServer(t *testing.T, keyName string, pub ed25519.PublicKey, priv ed25519.PrivateKey) *fakeTransit {
	t.Helper()
	return startFakeTransitServerWithKey(t, keyName, "ed25519", base64.StdEncoding.EncodeToString(pub), priv)
}

func startFakeTransitServerWithKey(t *testing.T, keyName, keyType, pubValue string, priv ed25519.PrivateKey) *fakeTransit {
	t.Helper()
	ft := &fakeTransit{keyType: keyType, pubValue: pubValue}
	ft.srv = httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		ft.requests.Add(1)
		if r.Header.Get("X-Vault-Token") != "test-transit-token" {
			http.Error(w, `{"errors":["permission denied"]}`, http.StatusForbidden)
			return
		}
		switch {
		case r.Method == http.MethodPost && r.URL.Path == "/v1/transit/sign/"+keyName:
			var req struct {
				Input string `json:"input"`
			}
			if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
				http.Error(w, `{"errors":["bad json"]}`, http.StatusBadRequest)
				return
			}
			raw, err := base64.StdEncoding.DecodeString(req.Input)
			if err != nil {
				http.Error(w, `{"errors":["bad base64"]}`, http.StatusBadRequest)
				return
			}
			sig := ed25519.Sign(priv, raw)
			_ = json.NewEncoder(w).Encode(map[string]any{
				"data": map[string]string{
					"signature": "vault:v1:" + base64.StdEncoding.EncodeToString(sig),
				},
			})
		case r.Method == http.MethodGet && r.URL.Path == "/v1/transit/keys/"+keyName:
			_ = json.NewEncoder(w).Encode(map[string]any{
				"data": map[string]any{
					"type":           ft.keyType,
					"latest_version": 1,
					"keys": map[string]any{
						"1": map[string]any{
							"public_key": ft.pubValue,
						},
					},
				},
			})
		default:
			http.NotFound(w, r)
		}
	}))
	t.Cleanup(ft.srv.Close)

	caPEM := pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: ft.srv.Certificate().Raw})
	ft.caPath = writeFile(t, "transit-ca.crt", caPEM)
	return ft
}

func useFakeTransit(t *testing.T, ft *fakeTransit) {
	t.Helper()
	t.Setenv(privateKeyEnv, "")
	t.Setenv(publicKeyEnv, "")
	t.Setenv(transitKeyEnv, "agent-release")
	t.Setenv("VAULT_ADDR", ft.srv.URL)
	t.Setenv("VAULT_TOKEN", "test-transit-token")
	t.Setenv("VAULT_CACERT", ft.caPath)
}

func TestTransitSignAndPublicKeyRoundTrip(t *testing.T) {
	pub, priv, err := ed25519.GenerateKey(nil)
	if err != nil {
		t.Fatalf("GenerateKey: %v", err)
	}
	useFakeTransit(t, startFakeTransitServer(t, "agent-release", pub, priv))

	var pubOut bytes.Buffer
	if err := runPublicKey(&pubOut); err != nil {
		t.Fatalf("transit public-key: %v", err)
	}
	if got := strings.TrimSpace(pubOut.String()); got != hex.EncodeToString(pub) {
		t.Fatalf("transit public-key = %s, want %s", got, hex.EncodeToString(pub))
	}

	artifact := []byte("transit signed tarball bytes \x00\xff")
	artifactPath := writeFile(t, "transit.tar.gz", artifact)
	t.Setenv(publicKeyEnv, hex.EncodeToString(pub))

	var sigOut bytes.Buffer
	if err := runSign([]string{"--artifact", artifactPath}, &sigOut); err != nil {
		t.Fatalf("transit sign: %v", err)
	}
	sig := strings.TrimSpace(sigOut.String())
	if err := runVerify([]string{"--artifact", artifactPath, "--signature", sig}); err != nil {
		t.Fatalf("verify transit signature: %v", err)
	}
}

func TestTransitSignRejectsMismatchedPinnedPublicKey(t *testing.T) {
	pub, priv, _ := ed25519.GenerateKey(nil)
	otherPub, _, _ := ed25519.GenerateKey(nil)
	useFakeTransit(t, startFakeTransitServer(t, "agent-release", pub, priv))
	t.Setenv(publicKeyEnv, hex.EncodeToString(otherPub))

	artifactPath := writeFile(t, "mismatch.tar.gz", []byte("payload"))
	err := runSign([]string{"--artifact", artifactPath}, &bytes.Buffer{})
	if !errors.Is(err, errVerificationFailed) {
		t.Fatalf("runSign error = %v, want %v", err, errVerificationFailed)
	}
}

func TestTransitPublicKeyRejectsNonEd25519Representations(t *testing.T) {
	pub, priv, _ := ed25519.GenerateKey(nil)
	longKey := base64.StdEncoding.EncodeToString(append(bytes.Repeat([]byte{0x30}, 12), pub...))

	cases := []struct {
		name     string
		keyType  string
		pubValue string
	}{
		{name: "non-ed25519 key type", keyType: "ecdsa-p256", pubValue: base64.StdEncoding.EncodeToString(pub)},
		{name: "longer than 32 bytes", keyType: "ed25519", pubValue: longKey},
		{name: "hex instead of base64", keyType: "ed25519", pubValue: hex.EncodeToString(pub)},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			ft := startFakeTransitServerWithKey(t, "agent-release", tc.keyType, tc.pubValue, priv)
			useFakeTransit(t, ft)

			var out bytes.Buffer
			err := runPublicKey(&out)
			if !errors.Is(err, errTransitKeyFailed) {
				t.Fatalf("runPublicKey error = %v, want %v", err, errTransitKeyFailed)
			}
			if out.Len() != 0 {
				t.Fatalf("runPublicKey printed %q for a rejected key", out.String())
			}
		})
	}
}

func TestTransitRejectsInvalidKeyNameWithoutRequest(t *testing.T) {
	pub, priv, _ := ed25519.GenerateKey(nil)
	ft := startFakeTransitServer(t, "agent-release", pub, priv)
	useFakeTransit(t, ft)
	t.Setenv(transitKeyEnv, "../escape")

	artifactPath := writeFile(t, "bad.tar.gz", []byte("payload"))
	err := runSign([]string{"--artifact", artifactPath}, &bytes.Buffer{})
	if !errors.Is(err, errTransitKeyInvalid) {
		t.Fatalf("runSign error = %v, want %v", err, errTransitKeyInvalid)
	}
	if n := ft.requests.Load(); n != 0 {
		t.Fatalf("transit server received %d requests for an invalid key name", n)
	}
}

func TestTransitRejectsMissingTokenWithoutRequest(t *testing.T) {
	pub, priv, _ := ed25519.GenerateKey(nil)
	ft := startFakeTransitServer(t, "agent-release", pub, priv)
	useFakeTransit(t, ft)
	t.Setenv("VAULT_TOKEN", "")
	t.Setenv("BAO_TOKEN", "")

	artifactPath := writeFile(t, "bad.tar.gz", []byte("payload"))
	err := runSign([]string{"--artifact", artifactPath}, &bytes.Buffer{})
	if !errors.Is(err, errTransitTokenMissing) {
		t.Fatalf("runSign error = %v, want %v", err, errTransitTokenMissing)
	}
	if n := ft.requests.Load(); n != 0 {
		t.Fatalf("transit server received %d requests without a token", n)
	}
}
