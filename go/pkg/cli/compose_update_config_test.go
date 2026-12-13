package cli

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"testing"

	"golang.org/x/crypto/bcrypt"
)

const legacySecretValue = "synthetic-legacy-value"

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

	opts := composeUpdateOptions{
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
	if cost, err := bcrypt.Cost(rawHash); err != nil || cost != 12 {
		t.Fatalf("expected srctl bcrypt cost 12, got %d (%v)", cost, err)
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

type composeFixture struct {
	opts      composeUpdateOptions
	env       map[string]string
	configDir string
	adminDir  string
	authDir   string
}

func newComposeFixture(t *testing.T, template string) *composeFixture {
	t.Helper()
	root := t.TempDir()
	f := &composeFixture{
		env:       map[string]string{"CNPG_HOST": "cnpg-test"},
		configDir: filepath.Join(root, "config"),
		adminDir:  filepath.Join(root, "admin"),
		authDir:   filepath.Join(root, "auth"),
	}
	templatePath := filepath.Join(root, "core.docker.json")
	if err := os.WriteFile(templatePath, []byte(template), 0o644); err != nil {
		t.Fatal(err)
	}
	f.opts = composeUpdateOptions{
		CertDir:      filepath.Join(root, "certs"),
		AuthDir:      f.authDir,
		AdminDir:     f.adminDir,
		ConfigDir:    f.configDir,
		TemplatePath: templatePath,
		LookupEnv: func(k string) (string, bool) {
			v, ok := f.env[k]
			return v, ok
		},
	}
	return f
}

func (f *composeFixture) readCore(t *testing.T) map[string]any {
	t.Helper()
	raw, err := os.ReadFile(filepath.Join(f.configDir, "core.json"))
	if err != nil {
		t.Fatal(err)
	}
	doc := map[string]any{}
	if err := json.Unmarshal(raw, &doc); err != nil {
		t.Fatal(err)
	}
	return doc
}

func TestComposeUpdateConfigRejectsEmptyRestoredAdminPassword(t *testing.T) {
	t.Parallel()

	f := newComposeFixture(t, `{}`)
	if err := os.MkdirAll(f.adminDir, 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(f.adminDir, "admin-password"), []byte("\n"), 0o600); err != nil {
		t.Fatal(err)
	}

	if err := runComposeUpdateConfig(f.opts); err == nil {
		t.Fatal("expected an empty admin password to be rejected")
	}
	if _, err := os.Stat(filepath.Join(f.authDir, "admin-password-hash")); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("no hash may be written for an empty password, stat err=%v", err)
	}
}

func TestComposeUpdateConfigFailsOnUnreadableCNPGPasswordFile(t *testing.T) {
	t.Parallel()

	f := newComposeFixture(t, `{}`)
	f.env["CNPG_PASSWORD_FILE"] = t.TempDir()

	if err := runComposeUpdateConfig(f.opts); err == nil {
		t.Fatal("expected an unreadable CNPG_PASSWORD_FILE to fail the bootstrap")
	}
}

func TestComposeUpdateConfigKeepsCNPGPasswordVerbatim(t *testing.T) {
	t.Parallel()

	f := newComposeFixture(t, `{}`)
	const password = "  padded secret  "
	f.env["CNPG_PASSWORD"] = password
	if err := runComposeUpdateConfig(f.opts); err != nil {
		t.Fatal(err)
	}

	doc := f.readCore(t)
	if got := doc["cnpg"].(map[string]any)["password"]; got != password {
		t.Fatalf("cnpg.password = %q", got)
	}
	if got := doc["database"].(map[string]any)["password"]; got != password {
		t.Fatalf("database.password = %q", got)
	}
}

func TestComposeUpdateConfigPreservesRestrictiveCoreJSONMode(t *testing.T) {
	t.Parallel()

	f := newComposeFixture(t, `{}`)
	if err := os.MkdirAll(f.configDir, 0o755); err != nil {
		t.Fatal(err)
	}
	corePath := filepath.Join(f.configDir, "core.json")
	if err := os.WriteFile(corePath, []byte(`{}`), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.Chmod(corePath, 0o600); err != nil {
		t.Fatal(err)
	}

	f.env["FORCE_REGENERATE_CONFIG"] = "true"
	if err := runComposeUpdateConfig(f.opts); err != nil {
		t.Fatal(err)
	}
	info, err := os.Stat(corePath)
	if err != nil {
		t.Fatal(err)
	}
	if info.Mode().Perm() != 0o600 {
		t.Fatalf("core.json mode = %v, want 0600", info.Mode().Perm())
	}
}

func TestComposeUpdateConfigTreatsNullLikeJQDefaults(t *testing.T) {
	t.Parallel()

	f := newComposeFixture(t, `{
		"nats": {"url": null, "domain": null, "security": null},
		"edge_onboarding": {
			"default_selectors": null,
			"default_metadata": {"checker": null},
			"join_token_ttl": null,
			"download_token_ttl": null
		}
	}`)
	if err := runComposeUpdateConfig(f.opts); err != nil {
		t.Fatal(err)
	}

	doc := f.readCore(t)
	nats := doc["nats"].(map[string]any)
	if nats["url"] != "nats://nats:4222" || nats["domain"] != "" {
		t.Fatalf("nats defaults not applied: %v", nats)
	}
	if sec, ok := nats["security"].(map[string]any); !ok || sec["mode"] != "mtls" {
		t.Fatalf("nats.security default not applied: %v", nats["security"])
	}
	edge := doc["edge_onboarding"].(map[string]any)
	if edge["default_selectors"] == nil || edge["join_token_ttl"] != "15m" || edge["download_token_ttl"] != "10m" {
		t.Fatalf("edge_onboarding defaults not applied: %v", edge)
	}
	if checker, ok := edge["default_metadata"].(map[string]any)["checker"].(map[string]any); !ok || len(checker) != 0 {
		t.Fatalf("default_metadata.checker default not applied: %v", edge["default_metadata"])
	}
}

func TestComposeUpdateConfigForceRegenerateAcceptsOnlyLegacySpellings(t *testing.T) {
	t.Parallel()

	for _, tc := range []struct {
		value  string
		reseed bool
	}{{"true", true}, {"TRUE", true}, {"1", true}, {"ON", true}, {"True", false}, {" true", false}, {"On", false}} {
		value, reseed := tc.value, tc.reseed
		f := newComposeFixture(t, `{"marker": "template"}`)
		if err := os.MkdirAll(f.configDir, 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(filepath.Join(f.configDir, "core.json"), []byte(`{"marker": "custom"}`), 0o644); err != nil {
			t.Fatal(err)
		}
		f.env["FORCE_REGENERATE_CONFIG"] = value
		if err := runComposeUpdateConfig(f.opts); err != nil {
			t.Fatal(err)
		}
		want := "custom"
		if reseed {
			want = "template"
		}
		if got := f.readCore(t)["marker"]; got != want {
			t.Fatalf("FORCE_REGENERATE_CONFIG=%q: marker = %v, want %q", value, got, want)
		}
	}
}

func TestComposeUpdateConfigPreservesLegacySecretWhenDestinationIsDirectory(t *testing.T) {
	t.Parallel()

	for legacyName, destPath := range map[string]string{
		"jwt-secret":          "auth/jwt-secret",
		"api-key":             "auth/api-key",
		"admin-password-hash": "auth/admin-password-hash",
		"edge-onboarding.key": "auth/edge-onboarding.key",
		"admin-password":      "admin/admin-password",
		"password.txt":        "admin/admin-password",
	} {
		t.Run(legacyName, func(t *testing.T) {
			t.Parallel()

			f := newComposeFixture(t, `{}`)
			legacy := filepath.Join(f.opts.CertDir, legacyName)
			if err := os.MkdirAll(f.opts.CertDir, 0o755); err != nil {
				t.Fatal(err)
			}
			if err := os.WriteFile(legacy, []byte(legacySecretValue), 0o600); err != nil {
				t.Fatal(err)
			}
			dest := filepath.Join(filepath.Dir(f.opts.CertDir), destPath)
			if err := os.MkdirAll(dest, 0o700); err != nil {
				t.Fatal(err)
			}

			if err := runComposeUpdateConfig(f.opts); !errors.Is(err, errNotRegularFile) {
				t.Fatalf("error = %v, want %v", err, errNotRegularFile)
			}
			raw, err := os.ReadFile(legacy)
			if err != nil || string(raw) != legacySecretValue {
				t.Fatalf("legacy secret was not preserved: %q, %v", raw, err)
			}
		})
	}
}

func TestComposeUpdateConfigMigratesLegacySecretOverEmptyDestination(t *testing.T) {
	t.Parallel()

	f := newComposeFixture(t, `{}`)
	for _, dir := range []string{f.opts.CertDir, f.authDir} {
		if err := os.MkdirAll(dir, 0o700); err != nil {
			t.Fatal(err)
		}
	}
	if err := os.WriteFile(filepath.Join(f.opts.CertDir, "edge-onboarding.key"), []byte("synthetic-edge-key"), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(f.authDir, "edge-onboarding.key"), nil, 0o600); err != nil {
		t.Fatal(err)
	}

	if err := runComposeUpdateConfig(f.opts); err != nil {
		t.Fatal(err)
	}
	if got := f.readCore(t)["edge_onboarding"].(map[string]any)["encryption_key"]; got != "synthetic-edge-key" {
		t.Fatalf("edge_onboarding.encryption_key = %q, want the legacy key", got)
	}
}

func TestComposeUpdateConfigRejectsBlankRestoredCredentials(t *testing.T) {
	t.Parallel()

	for _, tc := range []struct {
		path, legacyName, content string
	}{
		{"auth/jwt-secret", "jwt-secret", ""},
		{"auth/jwt-secret", "jwt-secret", "\n"},
		{"auth/api-key", "api-key", ""},
		{"auth/api-key", "api-key", "\n"},
		{"admin/admin-password", "admin-password", ""},
		{"admin/admin-password", "admin-password", "\n"},
		{"auth/admin-password-hash", "admin-password-hash", ""},
		{"auth/admin-password-hash", "admin-password-hash", "\n"},
		{"auth/edge-onboarding.key", "edge-onboarding.key", "\n"},
	} {
		t.Run(fmt.Sprintf("%s %q", tc.path, tc.content), func(t *testing.T) {
			t.Parallel()

			f := newComposeFixture(t, `{}`)
			if err := runComposeUpdateConfig(f.opts); err != nil {
				t.Fatal(err)
			}
			corePath := filepath.Join(f.configDir, "core.json")
			coreBefore, err := os.ReadFile(corePath)
			if err != nil {
				t.Fatal(err)
			}
			root := filepath.Dir(f.opts.CertDir)
			if err := os.WriteFile(filepath.Join(root, tc.path), []byte(tc.content), 0o600); err != nil {
				t.Fatal(err)
			}
			legacy := filepath.Join(f.opts.CertDir, tc.legacyName)
			if tc.content != "" {
				if err := os.MkdirAll(f.opts.CertDir, 0o755); err != nil {
					t.Fatal(err)
				}
				if err := os.WriteFile(legacy, []byte(legacySecretValue), 0o600); err != nil {
					t.Fatal(err)
				}
			}

			for _, force := range []string{"false", "true"} {
				f.env["FORCE_REGENERATE_CONFIG"] = force
				if err := runComposeUpdateConfig(f.opts); !errors.Is(err, errEmptyCredential) {
					t.Fatalf("force=%s: error = %v, want %v", force, err, errEmptyCredential)
				}
				coreAfter, err := os.ReadFile(corePath)
				if err != nil || !bytes.Equal(coreAfter, coreBefore) {
					t.Fatalf("force=%s: core.json changed after a rejected credential: %s, %v", force, coreAfter, err)
				}
			}

			f.env["FORCE_REGENERATE_CONFIG"] = "false"
			if err := os.Remove(corePath); err != nil {
				t.Fatal(err)
			}
			if err := runComposeUpdateConfig(f.opts); !errors.Is(err, errEmptyCredential) {
				t.Fatalf("initial seed: error = %v, want %v", err, errEmptyCredential)
			}
			if _, err := os.Stat(corePath); !errors.Is(err, os.ErrNotExist) {
				t.Fatalf("initial seed published core.json after a rejected credential, stat err=%v", err)
			}
			if tc.content != "" {
				if raw, err := os.ReadFile(legacy); err != nil || string(raw) != legacySecretValue {
					t.Fatalf("legacy secret was not preserved: %q, %v", raw, err)
				}
			}
		})
	}
}

func TestComposeUpdateConfigRejectsAdminHashWithoutPassword(t *testing.T) {
	t.Parallel()

	f := newComposeFixture(t, `{}`)
	if err := runComposeUpdateConfig(f.opts); err != nil {
		t.Fatal(err)
	}
	passwordPath := filepath.Join(f.adminDir, "admin-password")
	if err := os.Remove(passwordPath); err != nil {
		t.Fatal(err)
	}
	preserved := map[string][]byte{}
	for _, path := range []string{
		filepath.Join(f.configDir, "core.json"),
		filepath.Join(f.authDir, "admin-password-hash"),
		filepath.Join(f.authDir, "jwt-secret"),
	} {
		raw, err := os.ReadFile(path)
		if err != nil {
			t.Fatal(err)
		}
		preserved[path] = raw
	}

	if err := runComposeUpdateConfig(f.opts); !errors.Is(err, errOrphanedAdminHash) {
		t.Fatalf("error = %v, want %v", err, errOrphanedAdminHash)
	}
	if _, err := os.Stat(passwordPath); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("a password that cannot authenticate was generated, stat err=%v", err)
	}
	for path, before := range preserved {
		if after, err := os.ReadFile(path); err != nil || !bytes.Equal(after, before) {
			t.Fatalf("%s changed after a rejected restore: %v", path, err)
		}
	}
}

func TestComposeUpdateConfigRejectsNullCoreConfig(t *testing.T) {
	t.Parallel()

	for name, existing := range map[string]bool{"template": false, "existing config": true} {
		t.Run(name, func(t *testing.T) {
			t.Parallel()

			f := newComposeFixture(t, `null`)
			if err := os.MkdirAll(f.opts.CertDir, 0o755); err != nil {
				t.Fatal(err)
			}
			legacy := filepath.Join(f.opts.CertDir, "jwt-secret")
			if err := os.WriteFile(legacy, []byte(legacySecretValue), 0o600); err != nil {
				t.Fatal(err)
			}
			if existing {
				if err := os.WriteFile(f.opts.TemplatePath, []byte(`{}`), 0o644); err != nil {
					t.Fatal(err)
				}
				if err := os.MkdirAll(f.configDir, 0o755); err != nil {
					t.Fatal(err)
				}
				if err := os.WriteFile(filepath.Join(f.configDir, "core.json"), []byte(`null`), 0o600); err != nil {
					t.Fatal(err)
				}
			}

			if err := runComposeUpdateConfig(f.opts); !errors.Is(err, errNullCoreConfig) {
				t.Fatalf("error = %v, want %v", err, errNullCoreConfig)
			}
			if raw, err := os.ReadFile(legacy); err != nil || string(raw) != legacySecretValue {
				t.Fatalf("legacy secret was moved before the config was validated: %q, %v", raw, err)
			}
		})
	}
}

func TestComposeUpdateConfigRejectsHashThatDoesNotMatchPassword(t *testing.T) {
	t.Parallel()

	unrelated, err := bcrypt.GenerateFromPassword([]byte("synthetic-other-password"), bcrypt.MinCost)
	if err != nil {
		t.Fatal(err)
	}
	for name, tc := range map[string]struct {
		hash string
		want error
	}{
		"mismatched": {string(unrelated), bcrypt.ErrMismatchedHashAndPassword},
		"malformed":  {"not-a-bcrypt-hash", bcrypt.ErrHashTooShort},
	} {
		t.Run(name, func(t *testing.T) {
			t.Parallel()

			f := newComposeFixture(t, `{}`)
			if err := runComposeUpdateConfig(f.opts); err != nil {
				t.Fatal(err)
			}
			corePath := filepath.Join(f.configDir, "core.json")
			coreBefore, err := os.ReadFile(corePath)
			if err != nil {
				t.Fatal(err)
			}
			if err := os.WriteFile(filepath.Join(f.authDir, "admin-password-hash"), []byte(tc.hash), 0o600); err != nil {
				t.Fatal(err)
			}
			if err := os.MkdirAll(f.opts.CertDir, 0o755); err != nil {
				t.Fatal(err)
			}
			legacy := filepath.Join(f.opts.CertDir, "admin-password-hash")
			if err := os.WriteFile(legacy, []byte(legacySecretValue), 0o600); err != nil {
				t.Fatal(err)
			}

			if err := runComposeUpdateConfig(f.opts); !errors.Is(err, tc.want) {
				t.Fatalf("error = %v, want %v", err, tc.want)
			}
			if coreAfter, err := os.ReadFile(corePath); err != nil || !bytes.Equal(coreAfter, coreBefore) {
				t.Fatalf("core.json changed after a rejected hash: %v", err)
			}
			if raw, err := os.ReadFile(legacy); err != nil || string(raw) != legacySecretValue {
				t.Fatalf("legacy secret was not preserved: %q, %v", raw, err)
			}
		})
	}
}
