// Command addon-artifact-signature-tool signs and verifies native add-on
// pushed-artifacts (the per-arch tarball or bare binary) with the ServiceRadar
// agent release ed25519 key (issue 3425, add-native-addon-build-signing §2.2).
//
// The agent verifies a pushed-artifact with verifyAddonArtifactSignature ->
// ed25519.Verify(releasePublicKey, rawArtifactBytes, signature), reusing the
// existing agent release trust root (SERVICERADAR_AGENT_RELEASE_PUBLIC_KEY). This
// tool produces exactly that: a raw ed25519 signature over the artifact bytes,
// emitted hex-encoded (which the agent's decodeReleaseSignature accepts), so the
// build pipeline can sign each per-arch tarball and the control plane can record
// the value as the AddonAssignment's artifact_signature.
//
// Keys are read from the environment and never committed:
//
//	SERVICERADAR_AGENT_RELEASE_TRANSIT_KEY  (sign/public-key) OpenBao/Vault Transit ed25519 key name
//	VAULT_ADDR / BAO_ADDR / OPENBAO_ADDR    (transit)         OpenBao/Vault endpoint URL
//	VAULT_TOKEN / BAO_TOKEN                 (transit)         OpenBao/Vault token
//	VAULT_CACERT / BAO_CACERT / OPENBAO_CACERT (transit)      Optional PEM CA bundle path
//	SERVICERADAR_AGENT_RELEASE_PRIVATE_KEY  (sign)            ed25519 private key or 32-byte seed
//	SERVICERADAR_AGENT_RELEASE_PUBLIC_KEY   (verify)          ed25519 public key
//
// Local keys accept hex or base64. The private value may be a full 64-byte
// ed25519 private key or a 32-byte seed. With a Transit key configured, sign
// uses POST /v1/transit/sign/<key> instead of the local key and checks the
// signature against the configured public key when present. public-key prefers
// that explicit public key, then GET /v1/transit/keys/<key>, then derivation
// from the local private key. Transit errors do not fall back to local signing.
//
// Usage:
//
//	addon-artifact-signature-tool sign   --artifact <path> [--out <path>]
//	addon-artifact-signature-tool verify --artifact <path> --signature <hex|base64|@file>
//	addon-artifact-signature-tool public-key
//
// Exit codes: 0 success; 1 signing/verification failure; 2 usage/I-O error.
package main

import (
	"bytes"
	"crypto/ed25519"
	"crypto/tls"
	"crypto/x509"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"os"
	"strconv"
	"strings"
	"time"
)

const (
	privateKeyEnv = "SERVICERADAR_AGENT_RELEASE_PRIVATE_KEY"
	publicKeyEnv  = "SERVICERADAR_AGENT_RELEASE_PUBLIC_KEY"
	transitKeyEnv = "SERVICERADAR_AGENT_RELEASE_TRANSIT_KEY"
)

var (
	errUsage               = errors.New("usage")
	errArtifactRequired    = errors.New("--artifact is required")
	errSignatureRequired   = errors.New("--signature is required")
	errPrivateKeyUnset     = errors.New(privateKeyEnv + " is not set")
	errPublicKeyUnset      = errors.New(publicKeyEnv + " is not set")
	errPrivateKeyLength    = errors.New("release private key must decode to an ed25519 private key (64 bytes) or seed (32 bytes)")
	errPublicKeyLength     = errors.New("release public key must decode to 32 bytes")
	errSignatureLength     = errors.New("signature must decode to 64 bytes")
	errEncoding            = errors.New("value is not valid hex or base64")
	errVerificationFailed  = errors.New("signature verification failed")
	errTransitAddrMissing  = errors.New("VAULT_ADDR, BAO_ADDR, or OPENBAO_ADDR is required for transit signing")
	errTransitTokenMissing = errors.New("VAULT_TOKEN or BAO_TOKEN is required for transit signing")
	errTransitKeyInvalid   = errors.New(transitKeyEnv + " must be a valid transit key name")
	errTransitSignFailed   = errors.New("openbao transit sign failed")
	errTransitKeyFailed    = errors.New("openbao transit public key lookup failed")
	errTransitCACertParse  = errors.New("unable to parse transit CA certificate")
)

func main() {
	os.Exit(run(os.Args[1:], os.Stdout, os.Stderr))
}

func run(args []string, stdout, stderr io.Writer) int {
	if len(args) == 0 {
		fmt.Fprintf(stderr, "%s: %s <sign|verify|public-key> [args]\n", errUsage, toolName())
		return 2
	}
	var err error
	switch args[0] {
	case "sign":
		err = runSign(args[1:], stdout)
	case "verify":
		err = runVerify(args[1:])
	case "public-key":
		err = runPublicKey(stdout)
	default:
		fmt.Fprintf(stderr, "%s: unknown subcommand %q\n", errUsage, args[0])
		return 2
	}
	if err != nil {
		fmt.Fprintf(stderr, "error: %v\n", err)
		if errors.Is(err, errUsage) {
			return 2
		}
		return 1
	}
	return 0
}

func toolName() string {
	if len(os.Args) > 0 {
		return os.Args[0]
	}
	return "addon-artifact-signature-tool"
}

func runSign(args []string, stdout io.Writer) error {
	fs := flag.NewFlagSet("sign", flag.ContinueOnError)
	artifactPath := fs.String("artifact", "", "path to the artifact to sign (per-arch tarball or bare binary)")
	outPath := fs.String("out", "", "optional path to write the hex signature (default: stdout)")
	fs.SetOutput(io.Discard)
	if err := fs.Parse(args); err != nil {
		return errors.Join(errUsage, err)
	}
	if strings.TrimSpace(*artifactPath) == "" {
		return errArtifactRequired
	}

	data, err := os.ReadFile(*artifactPath)
	if err != nil {
		return err
	}

	var rawSig []byte
	if useTransit() {
		rawSig, err = transitSign(data)
		if err != nil {
			return err
		}
		if strings.TrimSpace(os.Getenv(publicKeyEnv)) != "" {
			pub, pubErr := publicKey()
			if pubErr != nil {
				return pubErr
			}
			if !ed25519.Verify(pub, data, rawSig) {
				return errVerificationFailed
			}
		}
	} else {
		priv, keyErr := privateKey()
		if keyErr != nil {
			return keyErr
		}
		rawSig = ed25519.Sign(priv, data)
	}

	sig := hex.EncodeToString(rawSig)
	if strings.TrimSpace(*outPath) != "" {
		return os.WriteFile(*outPath, []byte(sig+"\n"), 0o644)
	}
	fmt.Fprintln(stdout, sig)
	return nil
}

func runVerify(args []string) error {
	fs := flag.NewFlagSet("verify", flag.ContinueOnError)
	artifactPath := fs.String("artifact", "", "path to the artifact to verify")
	signature := fs.String("signature", "", "signature as hex/base64, or @file to read it from a file")
	fs.SetOutput(io.Discard)
	if err := fs.Parse(args); err != nil {
		return errors.Join(errUsage, err)
	}
	if strings.TrimSpace(*artifactPath) == "" {
		return errArtifactRequired
	}
	if strings.TrimSpace(*signature) == "" {
		return errSignatureRequired
	}

	pub, err := publicKey()
	if err != nil {
		return err
	}
	data, err := os.ReadFile(*artifactPath)
	if err != nil {
		return err
	}

	sigValue := *signature
	if path, ok := strings.CutPrefix(sigValue, "@"); ok {
		raw, readErr := os.ReadFile(path)
		if readErr != nil {
			return readErr
		}
		sigValue = string(raw)
	}
	sig, err := decodeKeyOrSignature(sigValue)
	if err != nil {
		return err
	}
	if len(sig) != ed25519.SignatureSize {
		return fmt.Errorf("%w: got %d", errSignatureLength, len(sig))
	}
	if !ed25519.Verify(pub, data, sig) {
		return errVerificationFailed
	}
	return nil
}

func runPublicKey(stdout io.Writer) error {
	// Prefer the configured public key; otherwise query OpenBao Transit or derive
	// it from the local private key.
	if raw := strings.TrimSpace(os.Getenv(publicKeyEnv)); raw != "" {
		pub, err := publicKey()
		if err != nil {
			return err
		}
		fmt.Fprintln(stdout, hex.EncodeToString(pub))
		return nil
	}
	if useTransit() {
		pub, err := transitPublicKey()
		if err != nil {
			return err
		}
		fmt.Fprintln(stdout, hex.EncodeToString(pub))
		return nil
	}
	priv, err := privateKey()
	if err != nil {
		return err
	}
	pub, ok := priv.Public().(ed25519.PublicKey)
	if !ok {
		return errPrivateKeyLength
	}
	fmt.Fprintln(stdout, hex.EncodeToString(pub))
	return nil
}

func useTransit() bool {
	return strings.TrimSpace(os.Getenv(transitKeyEnv)) != ""
}

func transitKeyName() (string, error) {
	name := strings.TrimSpace(os.Getenv(transitKeyEnv))
	if name == "" || strings.ContainsAny(name, "/\\?#@") || strings.Contains(name, "..") {
		return "", errTransitKeyInvalid
	}
	return name, nil
}

func firstNonEmptyEnv(keys ...string) string {
	for _, key := range keys {
		if value := strings.TrimSpace(os.Getenv(key)); value != "" {
			return value
		}
	}
	return ""
}

func vaultAddr() string {
	return strings.TrimRight(firstNonEmptyEnv("VAULT_ADDR", "BAO_ADDR", "OPENBAO_ADDR"), "/")
}

func vaultToken() string {
	return firstNonEmptyEnv("VAULT_TOKEN", "BAO_TOKEN")
}

func vaultHTTPClient() (*http.Client, error) {
	tlsConfig := &tls.Config{MinVersion: tls.VersionTLS12}
	if caFile := firstNonEmptyEnv("VAULT_CACERT", "BAO_CACERT", "OPENBAO_CACERT"); caFile != "" {
		pemBytes, err := os.ReadFile(caFile)
		if err != nil {
			return nil, err
		}
		roots := x509.NewCertPool()
		if !roots.AppendCertsFromPEM(pemBytes) {
			return nil, fmt.Errorf("%w: %s", errTransitCACertParse, caFile)
		}
		tlsConfig.RootCAs = roots
	}
	return &http.Client{
		Timeout:   60 * time.Second,
		Transport: &http.Transport{TLSClientConfig: tlsConfig},
	}, nil
}

func transitSign(data []byte) ([]byte, error) {
	keyName, err := transitKeyName()
	if err != nil {
		return nil, err
	}
	if vaultAddr() == "" {
		return nil, errTransitAddrMissing
	}
	if vaultToken() == "" {
		return nil, errTransitTokenMissing
	}

	body, err := json.Marshal(map[string]string{
		"input": base64.StdEncoding.EncodeToString(data),
	})
	if err != nil {
		return nil, err
	}

	var response struct {
		Data struct {
			Signature string `json:"signature"`
		} `json:"data"`
		Errors []string `json:"errors"`
	}
	if err := vaultJSON(http.MethodPost, "/v1/transit/sign/"+url.PathEscape(keyName), body, &response); err != nil {
		return nil, err
	}
	if len(response.Errors) > 0 {
		return nil, fmt.Errorf("%w: %s", errTransitSignFailed, strings.Join(response.Errors, "; "))
	}

	sigB64 := response.Data.Signature
	if idx := strings.LastIndex(sigB64, ":"); idx >= 0 {
		sigB64 = sigB64[idx+1:]
	}
	sig, err := decodeKeyOrSignature(sigB64)
	if err != nil {
		return nil, fmt.Errorf("%w: %w", errTransitSignFailed, err)
	}
	if len(sig) != ed25519.SignatureSize {
		return nil, fmt.Errorf("%w: expected %d-byte signature, got %d", errTransitSignFailed, ed25519.SignatureSize, len(sig))
	}
	return sig, nil
}

func transitPublicKey() (ed25519.PublicKey, error) {
	keyName, err := transitKeyName()
	if err != nil {
		return nil, err
	}
	if vaultAddr() == "" {
		return nil, errTransitAddrMissing
	}
	if vaultToken() == "" {
		return nil, errTransitTokenMissing
	}

	var response struct {
		Data struct {
			Type          string                    `json:"type"`
			LatestVersion int                       `json:"latest_version"`
			Keys          map[string]map[string]any `json:"keys"`
		} `json:"data"`
		Errors []string `json:"errors"`
	}
	if err := vaultJSON(http.MethodGet, "/v1/transit/keys/"+url.PathEscape(keyName), nil, &response); err != nil {
		return nil, err
	}
	if len(response.Errors) > 0 {
		return nil, fmt.Errorf("%w: %s", errTransitKeyFailed, strings.Join(response.Errors, "; "))
	}

	if response.Data.Type != "ed25519" {
		return nil, fmt.Errorf("%w: key type %q is not ed25519", errTransitKeyFailed, response.Data.Type)
	}

	version := response.Data.LatestVersion
	if version == 0 {
		version = 1
	}
	entry := response.Data.Keys[strconv.Itoa(version)]
	if entry == nil {
		return nil, fmt.Errorf("%w: missing key version %d", errTransitKeyFailed, version)
	}
	pubValue, _ := entry["public_key"].(string)
	keyBytes, err := base64.StdEncoding.DecodeString(pubValue)
	if err != nil {
		return nil, fmt.Errorf("%w: %w", errTransitKeyFailed, err)
	}
	if len(keyBytes) != ed25519.PublicKeySize {
		return nil, fmt.Errorf("%w: expected %d-byte public key, got %d", errTransitKeyFailed, ed25519.PublicKeySize, len(keyBytes))
	}
	return ed25519.PublicKey(keyBytes), nil
}

func vaultJSON(method, path string, body []byte, dest any) error {
	client, err := vaultHTTPClient()
	if err != nil {
		return err
	}
	var reader io.Reader
	if body != nil {
		reader = bytes.NewReader(body)
	}
	req, err := http.NewRequest(method, vaultAddr()+path, reader)
	if err != nil {
		return err
	}
	req.Header.Set("X-Vault-Token", vaultToken())
	if body != nil {
		req.Header.Set("Content-Type", "application/json")
	}
	resp, err := client.Do(req)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	payload, err := io.ReadAll(resp.Body)
	if err != nil {
		return err
	}
	if resp.StatusCode >= 300 {
		return fmt.Errorf("%w: %s: %s", errTransitSignFailed, resp.Status, strings.TrimSpace(string(payload)))
	}
	if dest == nil {
		return nil
	}
	return json.Unmarshal(payload, dest)
}

func privateKey() (ed25519.PrivateKey, error) {
	raw := strings.TrimSpace(os.Getenv(privateKeyEnv))
	if raw == "" {
		return nil, errPrivateKeyUnset
	}
	decoded, err := decodeKeyOrSignature(raw)
	if err != nil {
		return nil, fmt.Errorf("decode release private key: %w", err)
	}
	switch len(decoded) {
	case ed25519.PrivateKeySize:
		return ed25519.PrivateKey(decoded), nil
	case ed25519.SeedSize:
		return ed25519.NewKeyFromSeed(decoded), nil
	default:
		return nil, fmt.Errorf("%w: got %d", errPrivateKeyLength, len(decoded))
	}
}

func publicKey() (ed25519.PublicKey, error) {
	raw := strings.TrimSpace(os.Getenv(publicKeyEnv))
	if raw == "" {
		return nil, errPublicKeyUnset
	}
	decoded, err := decodeKeyOrSignature(raw)
	if err != nil {
		return nil, fmt.Errorf("decode release public key: %w", err)
	}
	if len(decoded) != ed25519.PublicKeySize {
		return nil, fmt.Errorf("%w: got %d", errPublicKeyLength, len(decoded))
	}
	return ed25519.PublicKey(decoded), nil
}

// decodeKeyOrSignature mirrors the agent's decodeReleaseSignature: try hex first,
// then the four base64 variants. Keeping the accepted encodings identical to the
// agent guarantees a signature this tool emits is one the agent can decode.
func decodeKeyOrSignature(value string) ([]byte, error) {
	clean := strings.TrimSpace(value)
	if clean == "" {
		return nil, errEncoding
	}
	if decoded, err := hex.DecodeString(clean); err == nil {
		return decoded, nil
	}
	for _, enc := range []*base64.Encoding{
		base64.StdEncoding,
		base64.RawStdEncoding,
		base64.URLEncoding,
		base64.RawURLEncoding,
	} {
		if decoded, err := enc.DecodeString(clean); err == nil {
			return decoded, nil
		}
	}
	return nil, errEncoding
}
