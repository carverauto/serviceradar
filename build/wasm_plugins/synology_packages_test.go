package main

import (
	"bytes"
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"crypto/x509"
	"encoding/base64"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"path/filepath"
	"reflect"
	"strconv"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/bazelbuild/rules_go/go/runfiles"
	"github.com/carverauto/serviceradar/go/pkg/addon"
	"github.com/carverauto/serviceradar/go/pkg/agent/dsm"
	"github.com/tetratelabs/wazero"
	"github.com/tetratelabs/wazero/api"
	"github.com/tetratelabs/wazero/imports/wasi_snapshot_preview1"
)

const (
	requestPath   = "/webapi/entry.cgi"
	sessionValue  = "synthetic-session-sentinel"
	csrfValue     = "synthetic-csrf-sentinel"
	secretValue   = "synthetic-pass-&+-sentinel"
	usernameValue = "synthetic-reader-sentinel"
	grantType     = "synology_packages.v1"
	nasUID        = "sr:synthetic-example-nas"
	observer      = "synthetic-observer"
	infoResponse  = `{"success":true,"data":{"SYNO.API.Auth":{"path":"entry.cgi","minVersion":1,"maxVersion":6},"SYNO.Core.Package":{"path":"entry.cgi","minVersion":2,"maxVersion":2}}}`
	loginResponse = `{"success":true,"data":{"sid":"` + sessionValue + `","synotoken":"` + csrfValue + `"}}`
	listResponse  = `{"success":true,"data":{"total":5,"packages":[
 {"id":"ExampleOne","version":"2.0.1","additional":{"status":"running"},"description":"private-field-sentinel"},
 {"id":"ExampleTwo","version":"3.0","additional":{"status":"stop"}},
 {"id":"ExampleThree","additional":{"status":"start_failed"}},
 {"id":"ExampleFour","version":"private-field-sentinel/invalid","additional":{"status":"private-field-sentinel"}},
 {"id":"ExampleFive"}]}}`
	logoutResponse = `{"success":true}`
)

var (
	errTrialGrant     = errors.New("unexpected grant")
	errTrialAdmission = errors.New("synthetic admission failure")
)

type trialBroker struct {
	calls   int
	expired bool
}

func (b *trialBroker) ResolveCredentialGrant(_ context.Context, grant addon.CredentialBrokerGrant) (addon.CredentialBrokerMaterial, error) {
	b.calls++
	if grant.GrantID != "synthetic-lease" {
		return addon.CredentialBrokerMaterial{}, errTrialGrant
	}
	expiry := time.Now().Add(time.Minute)
	if b.expired {
		expiry = time.Now().Add(-time.Minute)
	}
	return addon.CredentialBrokerMaterial{
		Fields:         map[string]string{"username": usernameValue, "password": secretValue},
		LeaseExpiresAt: expiry,
	}, nil
}

func trialBinding(t *testing.T, origin string, broker *trialBroker) dsm.Binding {
	t.Helper()
	u, err := url.Parse(origin)
	if err != nil {
		t.Fatal(err)
	}
	port, err := strconv.Atoi(u.Port())
	if err != nil {
		t.Fatal(err)
	}
	return dsm.Binding{
		AgentID: observer, DeviceUID: nasUID, Origin: origin, Broker: broker,
		Grant: addon.CredentialBrokerGrant{
			GrantID: "synthetic-lease", GrantType: grantType, Schema: addon.CredentialBrokerGrantSchemaV2,
			CredentialRuleID: "synthetic-rule", CredentialSecretRef: "synthetic-reference",
			ResolutionLocation: "agent", ExpiresAt: time.Now().Add(time.Minute).Format(time.RFC3339Nano),
			Consumer: map[string]string{"kind": "plugin", "id": "synology-packages", "purpose": "package_discovery"},
			Target:   addon.CredentialBrokerTarget{Kind: "device", DeviceUID: nasUID, AgentID: observer, BaseURL: origin},
			Allow: addon.CredentialBrokerACL{
				Hosts: []string{u.Hostname()}, Ports: []int{port}, Methods: []string{http.MethodPost}, Paths: []string{requestPath},
				Schemes:     []string{"https"},
				RequestBody: addon.CredentialBrokerRequestBodyPolicy{Mode: addon.CredentialBrokerRequestBodyModeTrustedRewrite, Handler: grantType},
			},
		},
	}
}

func TestSynologyRejectsUnsuitableBinding(t *testing.T) {
	cases := map[string]func(*dsm.Binding){
		"expired":              func(b *dsm.Binding) { b.Grant.ExpiresAt = time.Now().Add(-time.Minute).Format(time.RFC3339Nano) },
		"wrong purpose":        func(b *dsm.Binding) { b.Grant.Consumer["purpose"] = "configuration" },
		"wrong agent":          func(b *dsm.Binding) { b.AgentID = "another-observer" },
		"wrong device":         func(b *dsm.Binding) { b.DeviceUID = "sr:another-device" },
		"broad host":           func(b *dsm.Binding) { b.Grant.Allow.Hosts = []string{"*"} },
		"extra operation":      func(b *dsm.Binding) { b.Grant.Allow.Methods = append(b.Grant.Allow.Methods, http.MethodGet) },
		"body override":        func(b *dsm.Binding) { b.Grant.Allow.RequestBody.Handler = "raw" },
		"credential injection": func(b *dsm.Binding) { b.Grant.Inject = map[string]string{"type": "basic_auth"} },
		"path":                 func(b *dsm.Binding) { b.Grant.Allow.Paths = []string{"/webapi/*"} },
		"different port":       func(b *dsm.Binding) { b.Grant.Allow.Ports = []int{443} },
		"insecure":             func(b *dsm.Binding) { b.Origin = "http://nas.example.com:5001"; b.Grant.Target.BaseURL = b.Origin },
		"query":                func(b *dsm.Binding) { b.Origin += "?method=other"; b.Grant.Target.BaseURL = b.Origin },
	}
	for name, mutate := range cases {
		t.Run(name, func(t *testing.T) {
			runtime := wazero.NewRuntime(t.Context())
			defer func() { _ = runtime.Close(t.Context()) }()
			broker := new(trialBroker)
			b := trialBinding(t, "https://nas.example.com:5001", broker)
			mutate(&b)
			if err := b.Register(runtime.NewHostModuleBuilder("env"), func(context.Context, dsm.Page) error { return nil }); err == nil || broker.calls != 0 {
				t.Fatal("unauthorized binding accepted")
			}
		})
	}
}

func signedTrial(t *testing.T) []byte {
	t.Helper()
	file, err := runfiles.Rlocation(filepath.Join(os.Getenv("TEST_WORKSPACE"), "build/wasm_plugins/synology_packages_bundle.zip"))
	if err != nil {
		t.Fatal(err)
	}
	pub, key, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	t.Setenv(uploadSigningTransitKeyEnv, "")
	t.Setenv(uploadSigningPrivateKeyEnv, base64.StdEncoding.EncodeToString(key))
	t.Setenv(uploadSigningPublicKeyEnv, base64.StdEncoding.EncodeToString(pub))
	t.Setenv(uploadSigningSignerEnv, "synthetic-signer")
	t.Setenv(uploadSigningKeyIDEnv, "synthetic-signing-key")
	sig := filepath.Join(t.TempDir(), "upload-signature.json")
	if err := run([]string{"sign", "--bundle", file, "--out", sig}); err != nil {
		t.Fatal(err)
	}
	if err := run([]string{"verify", "--bundle", file, "--signature", sig}); err != nil {
		t.Fatal(err)
	}
	manifest, wasm, err := readBundleSourcesFromArchive(file)
	if err != nil {
		t.Fatal(err)
	}
	profile, err := parseManifest(manifest)
	if err != nil || profile["id"] != "synology-packages" || profile["entrypoint"] != "run_check" {
		t.Fatalf("unusable signed manifest: %v", err)
	}
	return wasm
}

type dsmCase struct {
	name                                string
	responses                           []string
	expired, untrusted, rejectAdmission bool
	wantRequests                        int32
	wantBrokerCalls                     int
	wantStatus                          string
	wantSummary                         string
}

func paddedValidList(size int) string {
	const base = `{"success":true,"data":{"total":1,"packages":[{"id":"ExampleOne","version":"2.0.1","additional":{"status":"running"},"description":"private-field-sentinel"}]}}`
	return base[:len(base)-1] + strings.Repeat(" ", size-len(base)) + "}"
}

func packageList(count int) string {
	var b strings.Builder
	b.WriteString(`{"success":true,"data":{"total":`)
	b.WriteString(strconv.Itoa(count))
	b.WriteString(`,"packages":[`)
	for i := range count {
		if i > 0 {
			b.WriteByte(',')
		}
		b.WriteString(`{"id":"Example`)
		b.WriteString(strconv.Itoa(i + 1))
		b.WriteString(`","version":"1.0","additional":{"status":"running"},"description":"private-field-sentinel"}`)
	}
	b.WriteString(`]}}`)
	return b.String()
}

func (s dsmCase) serve(t *testing.T, calls *atomic.Int32) http.HandlerFunc {
	t.Helper()
	forms := []url.Values{
		{"api": {"SYNO.API.Info"}, "version": {"1"}, "method": {"query"}, "query": {"SYNO.API.Auth,SYNO.Core.Package"}},
		{"api": {"SYNO.API.Auth"}, "version": {"6"}, "method": {"login"}, "account": {usernameValue}, "passwd": {secretValue}, "enable_syno_token": {"yes"}, "format": {"sid"}},
		{"api": {"SYNO.Core.Package"}, "version": {"2"}, "method": {"list"}, "additional": {`["status"]`}, "_sid": {sessionValue}},
		{"api": {"SYNO.API.Auth"}, "version": {"6"}, "method": {"logout"}, "_sid": {sessionValue}},
	}
	return func(w http.ResponseWriter, r *http.Request) {
		i := int(calls.Add(1)) - 1
		if i >= len(s.responses) || r.TLS == nil || r.Method != http.MethodPost || r.RequestURI != requestPath || r.ParseForm() != nil ||
			!reflect.DeepEqual(r.PostForm, forms[i]) {
			t.Errorf("unexpected provider operation at request %d", i+1)
			http.Error(w, "invalid", http.StatusBadRequest)
			return
		}
		csrf := ""
		if i >= 2 {
			csrf = csrfValue
		}
		if r.Header.Get("X-SYNO-TOKEN") != csrf {
			t.Error("wrong DSM token scope")
		}
		if s.responses[i] == "redirect" {
			http.Redirect(w, r, "/wrong", http.StatusTemporaryRedirect)
			return
		}
		_, _ = io.WriteString(w, s.responses[i])
	}
}

func TestSignedSynologyCollection(t *testing.T) {
	wasm := signedTrial(t)
	ctx := t.Context()
	config := wazero.NewRuntimeConfig().WithMemoryLimitPages(512).WithCloseOnContextDone(true)
	cache := wazero.NewCompilationCache()
	defer func() { _ = cache.Close(ctx) }()
	config = config.WithCompilationCache(cache)
	const (
		denied       = `{"success":false,"error":{"code":105,"detail":"private-field-sentinel"}}`
		partial      = `{"success":true,"data":{"total":2,"packages":[{"id":"ExampleOne"}]}}`
		missingTotal = `{"success":true,"data":{"packages":[{"id":"ExampleOne","version":"2.0.1","additional":{"status":"running"},"description":"private-field-sentinel"}]}}`
		nullTotal    = `{"success":true,"data":{"total":null,"packages":[{"id":"ExampleOne","version":"2.0.1","additional":{"status":"running"},"description":"private-field-sentinel"}]}}`
		duplicate    = `{"success":true,"data":{"total":2,"packages":[{"id":"ExampleOne"},{"id":"ExampleOne"}]}}`
		empty        = `{"success":true,"data":{"total":0,"packages":[]}}`
		unknown      = "UNKNOWN"

		summaryAccepted    = "Visible DSM package observations accepted"
		summaryDenied      = "DSM package access denied or grant expired"
		summaryTooLarge    = "DSM package list exceeds the supported size"
		summaryUnsupported = "DSM package API or version unavailable"
		summaryUnavailable = "DSM package observations unavailable"
		summaryRejected    = "DSM package observations were not accepted"
	)
	success := []string{infoResponse, loginResponse, listResponse, logoutResponse}
	reading := func(s string) []string { return []string{infoResponse, loginResponse, s, logoutResponse} }
	cases := []dsmCase{
		{name: "visible subset", responses: success, wantRequests: 4, wantBrokerCalls: 1, wantStatus: "OK", wantSummary: summaryAccepted},
		{name: "untrusted TLS", untrusted: true, wantStatus: unknown, wantSummary: summaryUnavailable},
		{name: "unsupported version", responses: []string{strings.Replace(infoResponse, `"maxVersion":2`, `"maxVersion":1`, 1)}, wantRequests: 1, wantStatus: unknown, wantSummary: summaryUnsupported},
		{name: "expired broker lease", responses: []string{infoResponse}, expired: true, wantRequests: 1, wantBrokerCalls: 1, wantStatus: unknown, wantSummary: summaryDenied},
		{name: "login denied", responses: []string{infoResponse, denied}, wantRequests: 2, wantBrokerCalls: 1, wantStatus: unknown, wantSummary: summaryDenied},
		{name: "redirect", responses: reading("redirect"), wantRequests: 4, wantBrokerCalls: 1, wantStatus: unknown, wantSummary: summaryUnavailable},
		{name: "logout not confirmed", responses: []string{infoResponse, loginResponse, listResponse, denied}, wantRequests: 4, wantBrokerCalls: 1, wantStatus: unknown, wantSummary: summaryUnavailable},
		{name: "admission refused", responses: success, rejectAdmission: true, wantRequests: 4, wantBrokerCalls: 1, wantStatus: unknown, wantSummary: summaryRejected},
		{name: "HTTP 200 permission denied", responses: reading(denied), wantRequests: 4, wantBrokerCalls: 1, wantStatus: unknown, wantSummary: summaryDenied},
		{name: "partial", responses: reading(partial), wantRequests: 4, wantBrokerCalls: 1, wantStatus: unknown, wantSummary: summaryUnavailable},
		{name: "missing total", responses: reading(missingTotal), wantRequests: 4, wantBrokerCalls: 1, wantStatus: unknown, wantSummary: summaryUnavailable},
		{name: "null total", responses: reading(nullTotal), wantRequests: 4, wantBrokerCalls: 1, wantStatus: unknown, wantSummary: summaryUnavailable},
		{name: "empty", responses: reading(empty), wantRequests: 4, wantBrokerCalls: 1, wantStatus: unknown, wantSummary: summaryUnavailable},
		{name: "duplicate", responses: reading(duplicate), wantRequests: 4, wantBrokerCalls: 1, wantStatus: unknown, wantSummary: summaryUnavailable},
		{name: "malformed", responses: reading("{"), wantRequests: 4, wantBrokerCalls: 1, wantStatus: unknown, wantSummary: summaryUnavailable},
		{name: "body limit", responses: reading(paddedValidList((2 << 20) + 1)), wantRequests: 4, wantBrokerCalls: 1, wantStatus: unknown, wantSummary: summaryTooLarge},
		{name: "package limit", responses: reading(packageList(257)), wantRequests: 4, wantBrokerCalls: 1, wantStatus: unknown, wantSummary: summaryTooLarge},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) { tc.execute(t, wasm, config) })
	}
}

func (s dsmCase) execute(t *testing.T, wasm []byte, config wazero.RuntimeConfig) {
	t.Helper()
	ctx, cancel := context.WithTimeout(t.Context(), 20*time.Second)
	defer cancel()
	var calls atomic.Int32
	server := httptest.NewTLSServer(s.serve(t, &calls))
	defer server.Close()
	broker := &trialBroker{expired: s.expired}
	b := trialBinding(t, server.URL, broker)
	b.Roots = x509.NewCertPool()
	if !s.untrusted {
		b.Roots.AddCert(server.Certificate())
	}
	runtime := wazero.NewRuntimeWithConfig(ctx, config)
	defer func() { _ = runtime.Close(ctx) }()
	if _, err := wasi_snapshot_preview1.Instantiate(ctx, runtime); err != nil {
		t.Fatal(err)
	}
	builder := runtime.NewHostModuleBuilder("env")
	var pages []dsm.Page
	before := time.Now()
	err := b.Register(builder, func(_ context.Context, p dsm.Page) error {
		pages = append(pages, p)
		if s.rejectAdmission {
			return errTrialAdmission
		}
		return nil
	})
	if err != nil {
		t.Fatal(err)
	}
	var results [][]byte
	builder.NewFunctionBuilder().WithFunc(func(_ context.Context, m api.Module, ptr, size uint32) int32 {
		payload, ok := m.Memory().Read(ptr, size)
		if !ok {
			return -1
		}
		results = append(results, bytes.Clone(payload))
		return 0
	}).Export("submit_result")
	if _, err := builder.Instantiate(ctx); err != nil {
		t.Fatal(err)
	}
	mod, err := runtime.InstantiateWithConfig(ctx, wasm, wazero.NewModuleConfig().WithStartFunctions())
	if err != nil {
		t.Fatal(err)
	}
	if _, err := mod.ExportedFunction("run_check").Call(ctx); err != nil {
		t.Fatal(err)
	}
	if calls.Load() != s.wantRequests || broker.calls != s.wantBrokerCalls {
		t.Fatalf("got %d requests and %d credential resolutions", calls.Load(), broker.calls)
	}
	s.checkResults(t, mod, results)
	s.checkPage(t, before, pages)
}

func (s dsmCase) checkResults(t *testing.T, mod api.Module, results [][]byte) {
	t.Helper()
	if len(results) != 1 {
		t.Fatalf("collector returned %d results", len(results))
	}
	var result map[string]any
	if err := json.Unmarshal(results[0], &result); err != nil {
		t.Fatal(err)
	}
	summary, _ := result["summary"].(string)
	if result["status"] != s.wantStatus || len(result) != 3 || summary != s.wantSummary || result["schema_version"] != float64(1) {
		t.Fatalf("unexpected collection summary: %s", results[0])
	}
	memory, ok := mod.Memory().Read(0, mod.Memory().Size())
	if !ok {
		t.Fatal("unreadable guest memory")
	}
	for _, sentinel := range []string{usernameValue, secretValue, csrfValue, sessionValue, "private-field-sentinel"} {
		if bytes.Contains(memory, []byte(sentinel)) {
			t.Fatal("sensitive or unprojected input reached the guest")
		}
	}
}

func (s dsmCase) checkPage(t *testing.T, before time.Time, pages []dsm.Page) {
	t.Helper()
	if s.wantStatus != "OK" && !s.rejectAdmission {
		if len(pages) != 0 {
			t.Fatal("invalid collection reached admission")
		}
		return
	}
	if len(pages) != 1 {
		t.Fatalf("got %d pages", len(pages))
	}
	p := pages[0]
	want := []dsm.Observation{
		{ServiceID: "ExampleOne", Version: "2.0.1", State: "running"},
		{ServiceID: "ExampleTwo", Version: "3.0", State: "stopped"},
		{ServiceID: "ExampleThree", State: "start_failed"},
		{ServiceID: "ExampleFour", State: "unknown"},
		{ServiceID: "ExampleFive", State: "unknown"},
	}
	if p.Schema != "serviceradar.service_observation.v1" || p.DeviceUID != nasUID || p.Source != "synology-packages" ||
		p.ObservedAt.Before(before) || p.ObservedAt.After(time.Now()) || p.CollectionID == "" || p.PageNumber != 1 || !p.FinalPage || p.Coverage != "visible_only" || !reflect.DeepEqual(p.Services, want) {
		t.Fatalf("incorrect service observation page: %+v", p)
	}
}

type assembledMetadata struct {
	PluginID       string `json:"plugin_id"`
	RepositoryName string `json:"repository_name"`
	BundleFile     string `json:"bundle_file"`
}

func readAssembledMetadata(t *testing.T, path string) assembledMetadata {
	t.Helper()
	raw, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	var meta assembledMetadata
	if err := json.Unmarshal(raw, &meta); err != nil {
		t.Fatal(err)
	}
	return meta
}

func TestSynologyPreviewExcludedFromReleaseDiscovery(t *testing.T) {
	ws := os.Getenv("TEST_WORKSPACE")
	releasePath, err := runfiles.Rlocation(filepath.Join(ws, "build/wasm_plugins/hello_wasm_bundle.metadata.json"))
	if err != nil {
		t.Fatal(err)
	}
	previewPath, err := runfiles.Rlocation(filepath.Join(ws, "build/wasm_plugins/synology_packages_bundle.preview.json"))
	if err != nil {
		t.Fatal(err)
	}
	dir := filepath.Dir(releasePath)
	if filepath.Dir(previewPath) != dir {
		t.Fatalf("release metadata (%s) and preview metadata (%s) are not in the same directory", releasePath, previewPath)
	}
	discovered, err := filepath.Glob(filepath.Join(dir, "*.metadata.json"))
	if err != nil {
		t.Fatal(err)
	}
	if len(discovered) != 1 || discovered[0] != releasePath {
		t.Fatalf("release discovery glob returned %v, want [%s]", discovered, releasePath)
	}
	release := readAssembledMetadata(t, discovered[0])
	if release != (assembledMetadata{
		PluginID:       "hello-wasm",
		RepositoryName: "wasm-plugin-hello-wasm",
		BundleFile:     "hello_wasm_bundle.zip",
	}) {
		t.Fatalf("unexpected release metadata: %+v", release)
	}
	preview := readAssembledMetadata(t, previewPath)
	if preview != (assembledMetadata{
		PluginID:       "synology-packages",
		RepositoryName: "wasm-plugin-synology-packages",
		BundleFile:     "synology_packages_bundle.zip",
	}) {
		t.Fatalf("unexpected preview metadata: %+v", preview)
	}
}
