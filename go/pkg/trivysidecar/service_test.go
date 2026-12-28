package trivysidecar

import (
	"context"
	"errors"
	"net/http"
	"net/http/httptest"
	"testing"
	"time"

	otlp "go.opentelemetry.io/proto/otlp/common/v1"
	"google.golang.org/protobuf/proto"

	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"
	"k8s.io/apimachinery/pkg/runtime"
	"k8s.io/apimachinery/pkg/types"
	dynamicfake "k8s.io/client-go/dynamic/fake"
)

var errPublishFailed = errors.New("publish failed")

type fakePublisher struct {
	calls int

	failFirst int
	payloads  [][]byte
	closed    bool
}

func (f *fakePublisher) IsClosed() bool { return f.closed }

func (f *fakePublisher) Publish(_ context.Context, _ string, payload []byte) error {
	f.calls++
	if f.calls <= f.failFirst {
		return errPublishFailed
	}

	if len(payload) > 0 {
		clone := make([]byte, len(payload))
		copy(clone, payload)
		f.payloads = append(f.payloads, clone)
	}

	return nil
}

func (f *fakePublisher) Close() {}

func (f *fakePublisher) IsConnected() bool { return true }

func TestProcessReportDeduplicatesByRevision(t *testing.T) {
	t.Parallel()

	pub := &fakePublisher{}
	cfg := Config{
		ClusterID:            "cluster-a",
		NATSSubjectPrefix:    "trivy.report",
		PublishTimeout:       time.Second,
		PublishMaxRetries:    0,
		PublishRetryDelay:    10 * time.Millisecond,
		PublishRetryMaxDelay: 20 * time.Millisecond,
	}

	svc := NewService(cfg, nil, nil, pub, NewMetrics())
	svc.clock = func() time.Time { return time.Date(2026, 3, 3, 10, 0, 0, 0, time.UTC) }

	kind := ReportKind{Kind: "VulnerabilityReport", Resource: "vulnerabilityreports", SubjectSuffix: "vulnerability", Namespaced: true}
	obj := &unstructured.Unstructured{Object: map[string]any{"apiVersion": "aquasecurity.github.io/v1alpha1", "kind": "VulnerabilityReport"}}
	obj.SetName("report-a")
	obj.SetNamespace("demo")
	obj.SetUID(types.UID("uid-a"))
	obj.SetResourceVersion("42")

	if err := svc.processReport(context.Background(), kind, obj.DeepCopy()); err != nil {
		t.Fatalf("processReport first call failed: %v", err)
	}

	if err := svc.processReport(context.Background(), kind, obj.DeepCopy()); err != nil {
		t.Fatalf("processReport duplicate call failed: %v", err)
	}

	obj.SetResourceVersion("43")
	if err := svc.processReport(context.Background(), kind, obj.DeepCopy()); err != nil {
		t.Fatalf("processReport updated revision failed: %v", err)
	}

	if pub.calls != 2 {
		t.Fatalf("expected 2 publish calls, got %d", pub.calls)
	}

	if got := svc.metrics.deduplicatedTotal.Load(); got != 1 {
		t.Fatalf("expected deduplicated_total=1, got %d", got)
	}
}

func TestPublishWithRetry(t *testing.T) {
	t.Parallel()

	pub := &fakePublisher{failFirst: 2}
	cfg := Config{
		ClusterID:            "cluster-a",
		NATSSubjectPrefix:    "trivy.report",
		PublishTimeout:       100 * time.Millisecond,
		PublishMaxRetries:    3,
		PublishRetryDelay:    5 * time.Millisecond,
		PublishRetryMaxDelay: 10 * time.Millisecond,
	}

	svc := NewService(cfg, nil, nil, pub, NewMetrics())
	payload, err := encodeReport(Envelope{EventID: "event-13", ReportKind: "VulnerabilityReport", ObservedAt: time.Unix(1893456000, 0)})
	if err != nil {
		t.Fatal(err)
	}
	err = svc.publishWithRetry(context.Background(), "VulnerabilityReport", "trivy.report.vulnerability", payload)
	if err != nil {
		t.Fatalf("publishWithRetry failed: %v", err)
	}

	if pub.calls != 3 {
		t.Fatalf("expected 3 publish attempts, got %d", pub.calls)
	}
}

func TestProcessReportAddsPodIdentityToCorrelation(t *testing.T) {
	t.Parallel()

	pod := &unstructured.Unstructured{
		Object: map[string]any{
			"apiVersion": "v1",
			"kind":       "Pod",
			"metadata": map[string]any{
				"name":      "target-pod",
				"namespace": "demo",
				"uid":       "pod-uid-1",
			},
			"spec": map[string]any{
				"nodeName": "worker-1",
			},
			"status": map[string]any{
				"podIP":  "10.42.0.10",
				"hostIP": "192.168.1.12",
			},
		},
	}

	cfg := Config{
		ClusterID:            "cluster-a",
		NATSSubjectPrefix:    "trivy.report",
		PublishTimeout:       time.Second,
		PublishMaxRetries:    0,
		PublishRetryDelay:    10 * time.Millisecond,
		PublishRetryMaxDelay: 20 * time.Millisecond,
	}
	kind := ReportKind{Kind: "VulnerabilityReport", Resource: "vulnerabilityreports", SubjectSuffix: "vulnerability", Namespaced: true}

	cases := []struct {
		name            string
		uid             string
		resourceVersion string
		extraLabels     map[string]any
		wantAgentID     string
	}{
		{
			name:            "node-only enrichment omits agent_id",
			uid:             "report-uid-1",
			resourceVersion: "21",
		},
		{
			name:            "explicit agent_id label survives pod enrichment",
			uid:             "report-uid-2",
			resourceVersion: "22",
			extraLabels: map[string]any{
				"serviceradar.agent_id": "agent-explicit-1",
			},
			wantAgentID: "agent-explicit-1",
		},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			t.Parallel()

			dynamicClient := dynamicfake.NewSimpleDynamicClient(runtime.NewScheme(), pod.DeepCopy())
			pub := &fakePublisher{}
			svc := NewService(cfg, nil, dynamicClient, pub, NewMetrics())

			labels := map[string]any{
				"trivy-operator.resource.kind":      "Pod",
				"trivy-operator.resource.name":      "target-pod",
				"trivy-operator.resource.namespace": "demo",
			}
			for key, value := range tc.extraLabels {
				labels[key] = value
			}

			report := &unstructured.Unstructured{Object: map[string]any{
				"apiVersion": "aquasecurity.github.io/v1alpha1",
				"kind":       "VulnerabilityReport",
				"metadata": map[string]any{
					"name":            "report-1",
					"namespace":       "demo",
					"uid":             tc.uid,
					"resourceVersion": tc.resourceVersion,
					"labels":          labels,
				},
			}}

			if err := svc.processReport(context.Background(), kind, report); err != nil {
				t.Fatalf("processReport failed: %v", err)
			}

			if len(pub.payloads) != 1 {
				t.Fatalf("expected one published payload, got %d", len(pub.payloads))
			}

			correlation := reportField(t, readReport(t, pub.payloads[0]), "correlation").GetKvlistValue()

			if reportField(t, correlation, "pod_ip").GetStringValue() != "10.42.0.10" {
				t.Fatalf("expected pod IP to be resolved, got %q", reportField(t, correlation, "pod_ip").GetStringValue())
			}

			if reportField(t, correlation, "host_ip").GetStringValue() != "192.168.1.12" {
				t.Fatalf("expected host IP to be resolved, got %q", reportField(t, correlation, "host_ip").GetStringValue())
			}

			if reportField(t, correlation, "node_name").GetStringValue() != "worker-1" {
				t.Fatalf("expected nodeName=worker-1, got %q", reportField(t, correlation, "node_name").GetStringValue())
			}

			if reportField(t, correlation, "pod_uid").GetStringValue() != "pod-uid-1" {
				t.Fatalf("expected pod UID to be resolved, got %q", reportField(t, correlation, "pod_uid").GetStringValue())
			}

			agentID, hasAgentID := lookupReportField(correlation, "agent_id")
			if tc.wantAgentID == "" {
				if hasAgentID {
					t.Fatalf("expected agent_id to be omitted without explicit label, got %q", agentID.GetStringValue())
				}
			} else if !hasAgentID || agentID.GetStringValue() != tc.wantAgentID {
				t.Fatalf("expected explicit agent_id=%q, got present=%v value=%q", tc.wantAgentID, hasAgentID, agentID.GetStringValue())
			}
		})
	}
}

func readReport(t *testing.T, b []byte) *otlp.KeyValueList {
	t.Helper()
	var fields otlp.KeyValueList
	if err := proto.Unmarshal(b, &fields); err != nil {
		t.Fatal(err)
	}
	return &fields
}

func lookupReportField(fields *otlp.KeyValueList, name string) (*otlp.AnyValue, bool) {
	for _, kv := range fields.GetValues() {
		if kv.Key == name {
			return kv.Value, true
		}
	}
	return nil, false
}

func reportField(t *testing.T, fields *otlp.KeyValueList, name string) *otlp.AnyValue {
	t.Helper()
	if value, ok := lookupReportField(fields, name); ok {
		return value
	}
	t.Fatalf("missing report field %q", name)
	return nil
}

func TestHealthzFailsWhenPublisherClosed(t *testing.T) {
	t.Parallel()

	pub := &fakePublisher{closed: false}
	svc := NewService(Config{}, nil, nil, pub, NewMetrics())
	srv := NewHTTPServer(":0", svc)

	req := httptest.NewRequestWithContext(t.Context(), http.MethodGet, "/healthz", nil)
	rec := httptest.NewRecorder()
	srv.healthz(rec, req)
	if rec.Code != http.StatusOK {
		t.Fatalf("expected 200 OK when publisher open, got %d", rec.Code)
	}

	pub.closed = true
	rec = httptest.NewRecorder()
	srv.healthz(rec, req)
	if rec.Code != http.StatusServiceUnavailable {
		t.Fatalf("expected 503 ServiceUnavailable when publisher closed, got %d", rec.Code)
	}
}
