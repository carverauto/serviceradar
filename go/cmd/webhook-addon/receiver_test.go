package main

import (
	"bytes"
	"context"
	"crypto/hmac"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"net"
	"net/http/httptest"
	"net/netip"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/carverauto/serviceradar/go/pkg/addon"
)

func TestDurableSignedDelivery(t *testing.T) {
	dir := t.TempDir()
	q, err := openSpool(dir)
	if err != nil {
		t.Fatal(err)
	}
	key := addon.CredentialMaterial{Value: "synthetic-signing-key", LeaseExpiresAtUnix: time.Now().Add(time.Hour).Unix()}
	r := &route{endpoint: endpoint{Limit: 30, MaxBytes: 1024, Subscriptions: []string{"push"}, Organizations: []string{"example"}, CIDRs: []netip.Prefix{netip.MustParsePrefix("192.0.2.0/24")}}, key: key}
	a := &receiver{queue: q, routes: map[string]*route{"/hook": r}}
	const body = `{"repository":{"id":3,"full_name":"example/widget"},"ref":"refs/heads/main","after":"abcd","private_field":"omit-me"}`
	mac := hmac.New(sha256.New, []byte(key.Value))
	mac.Write([]byte(body))
	send := func(payload, source string, want int) {
		t.Helper()
		req := httptest.NewRequestWithContext(t.Context(), "POST", "/hook", strings.NewReader(payload))
		req.Header.Set("Content-Type", "application/json")
		req.Header.Set("X-Forwarded-Proto", "https")
		req.Header.Set("X-Real-IP", source)
		req.Header.Set("X-GitHub-Delivery", "00000000-0000-4000-8000-000000000011")
		req.Header.Set("X-GitHub-Event", "push")
		req.Header.Set("X-Hub-Signature-256", "sha256="+hex.EncodeToString(mac.Sum(nil)))
		w := httptest.NewRecorder()
		a.ServeHTTP(w, req)
		if w.Code != want {
			t.Fatalf("got %d want %d", w.Code, want)
		}
	}
	send(body+" ", "192.0.2.1", 401)
	send(body, "198.51.100.2", 403)
	send(body, "192.0.2.1", 202)
	r.key.LeaseExpiresAtUnix = 1
	send(body, "192.0.2.1", 503)
	reloaded, err := openSpool(dir)
	if err != nil {
		t.Fatal(err)
	}
	frame := reloaded.front()
	if frame == nil || bytes.Contains(frame.Payload, []byte("omit-me")) || !bytes.Contains(frame.Payload, []byte("example/widget")) {
		t.Fatal("expected only allowed delivery fields")
	}
	if err = reloaded.ack(frame.Seq); err != nil {
		t.Fatal(err)
	}
	drained, err := openSpool(dir)
	if err != nil || drained.front() != nil {
		t.Fatal("ack did not survive restart")
	}
	if err = drained.enqueue(frame.Payload); err != nil || drained.front().Seq <= frame.Seq {
		t.Fatal("sequence reused after restart")
	}
}

func TestRelayWaitsForAckAndReplaysAcrossReconnect(t *testing.T) {
	dir := t.TempDir()
	q, err := openSpool(dir)
	if err != nil {
		t.Fatal(err)
	}
	a := &receiver{queue: q}
	if err = q.enqueue([]byte(`{"kind":"push"}`)); err != nil {
		t.Fatal(err)
	}
	if err = q.enqueue([]byte(`{"kind":"release"}`)); err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithTimeout(t.Context(), 3*time.Second)
	defer cancel()
	acks := make(chan uint64, 1)
	stream, err := a.RelayRecords(ctx, acks)
	if err != nil {
		t.Fatal(err)
	}
	first := <-stream
	if first == nil {
		t.Fatal("expected a queued record")
	}
	close(acks)
	if <-stream != nil {
		t.Fatal("second record sent before ack")
	}
	acks = make(chan uint64, 1)
	stream, err = a.RelayRecords(ctx, acks)
	if err != nil {
		t.Fatal(err)
	}
	if again := <-stream; again == nil || again.Seq != first.Seq || !bytes.Equal(first.Payload, again.Payload) {
		t.Fatal("unacknowledged record was lost")
	}
	acks <- first.Seq
	if next := <-stream; next == nil || next.Seq != first.Seq+1 {
		t.Fatal("ack did not advance the queue")
	}
}

func TestAppliedRevisionAndBackpressure(t *testing.T) {
	q, err := openSpool(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	a := &receiver{queue: q}
	cfg := []byte(`{"port":9847,"assignment":"00000000-0000-4000-8000-000000000001","revision":"` + strings.Repeat("a", 64) + `","endpoints":[]}`)
	result, err := a.Configure(context.Background(), cfg)
	if err != nil || !result.Accepted {
		t.Fatal("empty route set was not applied", err)
	}
	f := q.front()
	if f == nil || !bytes.Contains(f.Payload, []byte("applied.v1")) {
		t.Fatal("missing revision acknowledgement")
	}
	health, _ := a.Health(context.Background())
	if health.DegradationReason != "queued records: 1" {
		t.Fatal(health)
	}
	if err = q.ack(f.Seq); err != nil {
		t.Fatal(err)
	}
	health, _ = a.Health(context.Background())
	if health.Status != addon.HealthHealthy {
		t.Fatal(health)
	}
	if err = q.enqueue(make([]byte, (256<<10)+1)); err == nil {
		t.Fatal("oversize record accepted")
	}
	q.state.Pending = make([]json.RawMessage, 1024)
	if err = q.enqueue([]byte(`{}`)); err == nil {
		t.Fatal("record accepted by full queue")
	}
}

// The spec's dispositions: an in-scope ping or an unsubscribed event succeeds,
// a malformed in-scope delivery is invalid and an unscoped one is forbidden.
func TestProjectionDispositions(t *testing.T) {
	r := &route{endpoint: endpoint{Subscriptions: []string{"deployment_status", "workflow_run", "pull_request"}, Organizations: []string{"example"}}}
	repo := `"repository":{"id":7,"full_name":"Example/Widget"}`
	cases := []struct {
		name, kind, body string
		want             int
	}{
		{"ping", "ping", `{"hook_id":9,` + repo + `}`, 200},
		{"organization ping", "ping", `{"hook_id":9,"organization":{"login":"example"}}`, 200},
		{"ping without hook", "ping", `{` + repo + `}`, 400},
		{"ping with empty login", "ping", `{"hook_id":9,"organization":{"login":""}}`, 403},
		{"unsubscribed event", "release", `{` + repo + `,"release":{"tag_name":"v1"}}`, 204},
		{"unsupported event", "issues", `{` + repo + `}`, 204},
		{"nested repository name", "deployment_status", `{"repository":{"id":7,"full_name":"example/widget/extra"}}`, 400},
		{"missing repository id", "deployment_status", `{"repository":{"full_name":"example/widget"}}`, 403},
		{"other organization", "deployment_status", `{"repository":{"id":7,"full_name":"other/widget"}}`, 403},
		{"empty deployment state", "deployment_status", `{` + repo + `,"deployment":{"environment":"blue","sha":"def456"},"deployment_status":{"state":""}}`, 400},
		{"workflow without action", "workflow_run", `{` + repo + `,"workflow_run":{"workflow_id":5,"head_branch":"main","head_sha":"abc123"}}`, 400},
		{"workflow without id", "workflow_run", `{` + repo + `,"action":"completed","workflow_run":{"head_branch":"main","head_sha":"abc123"}}`, 400},
		{"completed workflow", "workflow_run", `{` + repo + `,"action":"completed","workflow_run":{"workflow_id":5,"head_branch":"main","head_sha":"abc123","conclusion":"failure","updated_at":"2026-01-02T03:04:05Z"}}`, 200},
	}
	for _, c := range cases {
		if _, got := r.project(c.kind, []byte(c.body)); got != c.want {
			t.Errorf("%s: got %d want %d", c.name, got, c.want)
		}
	}
}

func TestPullRequestRelayKeepsProviderTime(t *testing.T) {
	r := &route{endpoint: endpoint{Subscriptions: []string{"pull_request"}}}
	p, status := r.project("pull_request", []byte(`{"action":"opened","repository":{"id":7,"full_name":"example/widget"},"pull_request":{"title":"omit-me","updated_at":"2026-01-02T03:04:05Z","head":{"sha":"abc123"}}}`))
	if status != 200 {
		t.Fatal(status)
	}
	relayed, err := json.Marshal(p)
	if err != nil {
		t.Fatal(err)
	}
	var decoded struct {
		Pull map[string]any `json:"pull_request"`
	}
	if err = json.Unmarshal(relayed, &decoded); err != nil {
		t.Fatal(err)
	}
	if decoded.Pull["updated_at"] != "2026-01-02T03:04:05Z" || bytes.Contains(relayed, []byte("omit-me")) {
		t.Fatalf("relayed pull request %s", relayed)
	}
}

func TestMalformedEventHeaderRejected(t *testing.T) {
	q, err := openSpool(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	key := addon.CredentialMaterial{Value: "synthetic-signing-key", LeaseExpiresAtUnix: time.Now().Add(time.Hour).Unix()}
	a := &receiver{queue: q, routes: map[string]*route{"/hook": {endpoint: endpoint{Limit: 30, MaxBytes: 1024, Subscriptions: []string{"push"}}, key: key}}}
	const body = `{"repository":{"id":3,"full_name":"example/widget"}}`
	mac := hmac.New(sha256.New, []byte(key.Value))
	mac.Write([]byte(body))
	req := httptest.NewRequestWithContext(t.Context(), "POST", "/hook", strings.NewReader(body))
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("X-Forwarded-Proto", "https")
	req.Header.Set("X-GitHub-Delivery", "00000000-0000-4000-8000-000000000012")
	req.Header.Set("X-GitHub-Event", "Issues; drop")
	req.Header.Set("X-Hub-Signature-256", "sha256="+hex.EncodeToString(mac.Sum(nil)))
	w := httptest.NewRecorder()
	a.ServeHTTP(w, req)
	if w.Code != 400 || q.front() != nil {
		t.Fatalf("got %d", w.Code)
	}
}

// An assigned receiver keeps its backlog through grant replacement, revocation
// and restart: a replaced key stops verifying, a revoked route stops accepting
// while queued deliveries survive, and a restarted receiver drains them in order.
func TestAssignedReceiverRenewalRevocationRestartAndDrain(t *testing.T) {
	const assignment = "00000000-0000-4000-8000-000000000041"
	const id = "00000000-0000-4000-8000-000000000042"
	const body = `{"repository":{"id":3,"full_name":"example/widget"},"ref":"refs/heads/main","after":"abcd"}`
	probe, err := (&net.ListenConfig{}).Listen(t.Context(), "tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	port := probe.Addr().(*net.TCPAddr).Port
	_ = probe.Close()
	lease := time.Now().Add(time.Hour).Unix()
	configure := func(a *receiver, revision string, grants map[string]string) {
		t.Helper()
		endpoints := make([]map[string]any, 0, len(grants))
		credentials := make([]addon.CredentialMaterial, 0, len(grants))
		for grant, key := range grants {
			endpoints = append(endpoints, map[string]any{"id": id, "assignment": assignment, "grant": grant, "limit": 30, "maxBytes": 1024, "subscriptions": []string{"push"}})
			credentials = append(credentials, addon.CredentialMaterial{GrantID: grant, Value: key, LeaseExpiresAtUnix: lease})
		}
		cfg, err := json.Marshal(map[string]any{"assignment": assignment, "revision": strings.Repeat(revision, 64), "port": port, "endpoints": endpoints, addon.CredentialConfigKey: map[string]any{"credentials": credentials}})
		if err != nil {
			t.Fatal(err)
		}
		if result, err := a.Configure(t.Context(), cfg); err != nil || !result.Accepted {
			t.Fatal("configuration rejected", result.Error, err)
		}
	}
	send := func(a *receiver, key, delivery string, want int) {
		t.Helper()
		mac := hmac.New(sha256.New, []byte(key))
		mac.Write([]byte(body))
		req := httptest.NewRequestWithContext(t.Context(), "POST", "/api/webhooks/v1/"+id, strings.NewReader(body))
		req.Header.Set("Content-Type", "application/json")
		req.Header.Set("X-Forwarded-Proto", "https")
		req.Header.Set("X-GitHub-Delivery", delivery)
		req.Header.Set("X-GitHub-Event", "push")
		req.Header.Set("X-Hub-Signature-256", "sha256="+hex.EncodeToString(mac.Sum(nil)))
		w := httptest.NewRecorder()
		a.ServeHTTP(w, req)
		if w.Code != want {
			t.Fatalf("delivery %s: got %d want %d", delivery, w.Code, want)
		}
	}

	dir := t.TempDir()
	q, err := openSpool(dir)
	if err != nil {
		t.Fatal(err)
	}
	a := &receiver{queue: q}
	configure(a, "a", map[string]string{"grant-1": "synthetic-key-1"})
	send(a, "synthetic-key-1", "00000000-0000-4000-8000-000000000051", 202)

	configure(a, "b", map[string]string{"grant-2": "synthetic-key-2"})
	send(a, "synthetic-key-1", "00000000-0000-4000-8000-000000000052", 401)
	send(a, "synthetic-key-2", "00000000-0000-4000-8000-000000000053", 202)

	configure(a, "c", nil)
	send(a, "synthetic-key-2", "00000000-0000-4000-8000-000000000054", 404)
	a.mu.Lock()
	listening := a.server != nil
	a.mu.Unlock()
	if listening {
		t.Fatal("revoked receiver still listening")
	}

	restarted, err := openSpool(dir)
	if err != nil {
		t.Fatal(err)
	}
	b := &receiver{queue: restarted}
	configure(b, "d", map[string]string{"grant-2": "synthetic-key-2"})
	defer func() {
		b.mu.Lock()
		if b.server != nil {
			_ = b.server.Close()
		}
		b.mu.Unlock()
	}()
	ctx, cancel := context.WithTimeout(t.Context(), 10*time.Second)
	defer cancel()
	acks := make(chan uint64, 1)
	stream, err := b.RelayRecords(ctx, acks)
	if err != nil {
		t.Fatal(err)
	}
	var order []string
	for len(order) < 6 {
		frame := <-stream
		if frame == nil {
			t.Fatalf("relay stopped after %v", order)
		}
		var record struct {
			Schema   string `json:"schema"`
			Revision string `json:"revision"`
			Delivery string `json:"delivery"`
		}
		if err = json.Unmarshal(frame.Payload, &record); err != nil {
			t.Fatal(err)
		}
		if record.Schema == "applied.v1" {
			order = append(order, record.Revision[:1])
		} else {
			order = append(order, record.Delivery[len(record.Delivery)-2:])
		}
		acks <- frame.Seq
	}
	cancel()
	for range stream {
	}
	if want := []string{"a", "51", "b", "53", "c", "d"}; !slices.Equal(order, want) {
		t.Fatalf("drained %v want %v", order, want)
	}
}

// GitHub sends application/json, optionally with parameters. Prefixes such as
// application/jsonp and unparsable parameters are not JSON deliveries.
func TestContentTypeMustBeExactJSONMediaType(t *testing.T) {
	q, err := openSpool(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	key := addon.CredentialMaterial{Value: "synthetic-signing-key", LeaseExpiresAtUnix: time.Now().Add(time.Hour).Unix()}
	a := &receiver{queue: q, routes: map[string]*route{"/hook": {endpoint: endpoint{Limit: 30, MaxBytes: 1024, Subscriptions: []string{"push"}}, key: key}}}
	const body = `{"repository":{"id":3,"full_name":"example/widget"},"ref":"refs/heads/main","after":"abcd"}`
	mac := hmac.New(sha256.New, []byte(key.Value))
	mac.Write([]byte(body))
	for i, tc := range []struct {
		contentType string
		want        int
	}{
		{"application/jsonp", 400},
		{"application/json-seq", 400},
		{"application/json; charset", 400},
		{"text/plain", 400},
		{"Application/JSON; charset=utf-8", 202},
	} {
		req := httptest.NewRequestWithContext(t.Context(), "POST", "/hook", strings.NewReader(body))
		req.Header.Set("Content-Type", tc.contentType)
		req.Header.Set("X-Forwarded-Proto", "https")
		req.Header.Set("X-GitHub-Delivery", "00000000-0000-4000-8000-00000000002"+string(rune('0'+i)))
		req.Header.Set("X-GitHub-Event", "push")
		req.Header.Set("X-Hub-Signature-256", "sha256="+hex.EncodeToString(mac.Sum(nil)))
		w := httptest.NewRecorder()
		a.ServeHTTP(w, req)
		if w.Code != tc.want {
			t.Fatalf("%q: got %d want %d", tc.contentType, w.Code, tc.want)
		}
	}
}

// A receiver restarted with a full spool must still accept configuration and
// drain, with its revision report queued once an acknowledgement frees room.
func TestRestartWithFullSpoolDrainsBacklog(t *testing.T) {
	large := []byte(`"` + strings.Repeat("a", 250<<10) + `"`)
	for name, fill := range map[string]func(*spool) int{
		"record limit": func(q *spool) int {
			pending := make([]json.RawMessage, 1024)
			for i := range pending {
				pending[i] = json.RawMessage(`{"kind":"push"}`)
			}
			if err := q.commit(snapshot{Last: 1024, Pending: pending}); err != nil {
				t.Fatal(err)
			}
			return 1024
		},
		"byte limit": func(q *spool) int {
			n := 0
			for q.enqueue(large) == nil {
				n++
			}
			if n == 0 || n >= 1024 {
				t.Fatalf("byte limit not reached by size: %d", n)
			}
			return n
		},
	} {
		t.Run(name, func(t *testing.T) {
			dir := t.TempDir()
			q, err := openSpool(dir)
			if err != nil {
				t.Fatal(err)
			}
			queued := fill(q)
			restarted, err := openSpool(dir)
			if err != nil {
				t.Fatal(err)
			}
			a := &receiver{queue: restarted}
			cfg := []byte(`{"port":9847,"assignment":"00000000-0000-4000-8000-000000000001","revision":"` + strings.Repeat("b", 64) + `","endpoints":[]}`)
			result, err := a.Configure(t.Context(), cfg)
			if err != nil || !result.Accepted {
				t.Fatal("configuration rejected with a full spool", result.Error, err)
			}
			if err = restarted.enqueue(large); err == nil {
				t.Fatal("new ingress accepted while the spool is full")
			}
			ctx, cancel := context.WithTimeout(t.Context(), 10*time.Second)
			defer cancel()
			acks := make(chan uint64, 1)
			stream, err := a.RelayRecords(ctx, acks)
			if err != nil {
				t.Fatal(err)
			}
			for i := 0; i < queued; i++ {
				frame := <-stream
				if frame == nil {
					t.Fatalf("relay stopped after %d of %d records", i, queued)
				}
				if bytes.Contains(frame.Payload, []byte("applied.v1")) {
					t.Fatal("report jumped ahead of earlier deliveries")
				}
				acks <- frame.Seq
			}
			if report := <-stream; report == nil || !bytes.Contains(report.Payload, []byte("applied.v1")) {
				t.Fatal("revision report was not queued after capacity returned")
			}
		})
	}
}
