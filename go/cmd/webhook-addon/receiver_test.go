package main

import (
	"bytes"
	"context"
	"crypto/hmac"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"net/http/httptest"
	"net/netip"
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
		req := httptest.NewRequest("POST", "/hook", strings.NewReader(payload))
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
