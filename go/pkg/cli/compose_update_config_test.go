package cli

import (
	"encoding/json"
	"os"
	"path/filepath"
	"testing"

	"golang.org/x/crypto/bcrypt"
)

func TestRunComposeUpdateConfigGeneratesSecretsAndPatchesCoreJSON(t *testing.T) {
	t.Parallel()

	root := t.TempDir()
	certDir := filepath.Join(root, "certs")
	authDir := filepath.Join(root, "auth")
	adminDir := filepath.Join(root, "admin")
	configDir := filepath.Join(root, "config")
	templatePath := filepath.Join(root, "core.docker.json")

	if err := os.MkdirAll(certDir, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(templatePath, []byte(`{"auth":{},"srql":{"enabled":true}}`), 0o644); err != nil {
		t.Fatal(err)
	}

	env := map[string]string{
		"CNPG_HOST":     "cnpg-test",
		"CNPG_PORT":     "5432",
		"CNPG_DATABASE": "serviceradar",
		"CNPG_USERNAME": "serviceradar",
		"CNPG_PASSWORD": "synthetic-password",
		"CNPG_SSL_MODE": "verify-full",
	}

	opts := ComposeUpdateOptions{
		CertDir:      certDir,
		AuthDir:      authDir,
		AdminDir:     adminDir,
		ConfigDir:    configDir,
		TemplatePath: templatePath,
		LookupEnv: func(k string) (string, bool) {
			v, ok := env[k]
			return v, ok
		},
	}

	if err := runComposeUpdateConfig(opts); err != nil {
		t.Fatalf("first run failed: %v", err)
	}

	rawCore, err := os.ReadFile(filepath.Join(configDir, "core.json"))
	if err != nil {
		t.Fatal(err)
	}
	var doc map[string]any
	if err := json.Unmarshal(rawCore, &doc); err != nil {
		t.Fatal(err)
	}
	if _, hasSRQL := doc["srql"]; hasSRQL {
		t.Fatal("expected legacy srql key to be removed")
	}

	rawPwd, err := os.ReadFile(filepath.Join(adminDir, "admin-password"))
	if err != nil {
		t.Fatal(err)
	}
	rawHash, err := os.ReadFile(filepath.Join(authDir, "admin-password-hash"))
	if err != nil {
		t.Fatal(err)
	}
	if err := bcrypt.CompareHashAndPassword(rawHash, rawPwd); err != nil {
		t.Fatalf("bcrypt hash does not match generated admin password: %v", err)
	}

	// Second run must preserve generated secrets idempotently.
	firstJWT, err := os.ReadFile(filepath.Join(authDir, "jwt-secret"))
	if err != nil {
		t.Fatal(err)
	}
	if err := runComposeUpdateConfig(opts); err != nil {
		t.Fatalf("second run failed: %v", err)
	}
	secondJWT, err := os.ReadFile(filepath.Join(authDir, "jwt-secret"))
	if err != nil {
		t.Fatal(err)
	}
	if string(firstJWT) != string(secondJWT) {
		t.Fatalf("expected idempotent jwt secret, got %q != %q", firstJWT, secondJWT)
	}
}
