package k8sinventory

import (
	"bytes"
	"strconv"
	"testing"
	"time"

	collectorv1 "github.com/carverauto/serviceradar/proto/collector/v1"
	edgev1 "github.com/carverauto/serviceradar/proto/edge/v1"
	"google.golang.org/protobuf/proto"
)

func exampleEndpoints(now time.Time) Snapshot {
	return Snapshot{
		ClusterID: "example", GeneratedAt: now,
		Endpoints: []Endpoint{{
			ClusterID: "example", IP: "192.0.2.10", Hostname: "api.example", Port: 443, Protocol: "TCP",
			Namespace: "example", ServiceName: "sample", ServiceUID: "service-example",
			GatewayName: "gateway-example", GatewayClass: "class-example", ListenerName: "tls",
			RouteKind: "HTTPRoute", RouteName: "route-example",
			BackendRefs: []BackendRef{{Kind: "Service", Name: "sample", Namespace: "example", Port: 8443, Weight: 3}},
			EndpointTargets: []EndpointTarget{{IP: "192.0.2.20", Port: 9443, Protocol: "TCP", Ready: false,
				PodName: "pod-example", NodeName: "node.example", PodNamespace: "example"}},
			ServiceTargetPort: 9443, ServiceTargetName: "https",
			Annotations: map[string]string{"example.com/role": "edge", "example.com/zone": "z"},
			ObservedAt:  now.Add(-time.Second),
		}},
		Hints: []CorrelationHint{{PublicIP: "192.0.2.10", PublicPort: 443, BackendIP: "192.0.2.20",
			BackendPort: 9443, Protocol: "TCP", ServiceName: "sample", Namespace: "example"}},
	}
}

func TestEndpointFrameRetainsTopologyAndHasAStableContentDigest(t *testing.T) {
	now := time.Date(2030, 1, 1, 0, 0, 0, 123456789, time.UTC)
	state := exampleEndpoints(now)
	msg := endpointMessage(state)
	key, buf, err := snapshotDigest(msg)
	if err != nil {
		t.Fatal(err)
	}
	data, err := encodeEndpoints(publishModeNATS, state, msg, buf)
	if err != nil {
		t.Fatal(err)
	}
	var got edgev1.K8SPublicEndpointsSnapshotV1
	if err := proto.Unmarshal(data, &got); err != nil {
		t.Fatal(err)
	}
	if got.SchemaVersion != "serviceradar.k8s_public_endpoints.v1" || got.ClusterId != "example" ||
		got.GeneratedAt != "2030-01-01T00:00:00.123456789Z" || got.AgentId != "" || len(got.Endpoints) != 1 ||
		got.EndpointCount == nil || *got.EndpointCount != 1 ||
		len(got.CorrelationHints) != 1 || got.CorrelationHints[0].BackendPort != 9443 {
		t.Fatalf("unexpected snapshot: %v", &got)
	}
	row := got.Endpoints[0]
	if row.ObservedAt != "2029-12-31T23:59:59.123456789Z" || row.Port != 443 ||
		row.Annotations["example.com/role"] != "edge" || row.ServiceTargetPort != 9443 ||
		len(row.BackendRefs) != 1 || row.BackendRefs[0].Weight != 3 || len(row.EndpointTargets) != 1 ||
		row.EndpointTargets[0].Ready || row.EndpointTargets[0].NodeName != "node.example" || row.RouteName != "route-example" {
		t.Fatalf("unexpected endpoint: %v", row)
	}
	for i := 0; i < 20; i++ {
		next := exampleEndpoints(now)
		next.Endpoints[0].Annotations = map[string]string{"example.com/zone": "z", "example.com/role": "edge"}
		msg := endpointMessage(next)
		frame, err := encodeEndpoints(publishModeNATS, next, msg, nil)
		if err != nil || !bytes.Equal(frame, data) {
			t.Fatalf("nondeterministic map order: %v", err)
		}
	}
	later := exampleEndpoints(now.Add(time.Minute))
	if next, _, err := snapshotDigest(endpointMessage(later)); err != nil || next != key {
		t.Fatalf("timestamps changed the content digest: %v", err)
	}
	later.Endpoints[0].EndpointTargets[0].Ready = true
	if next, _, err := snapshotDigest(endpointMessage(later)); err != nil || next == key {
		t.Fatalf("readiness change not detected: %v", err)
	}
}

func exampleNodes(now time.Time, count int) NodeSnapshot {
	nodes := make([]NodeInventory, count)
	for i := range nodes {
		nodes[i] = NodeInventory{ClusterID: "example", Name: "node-" + strconv.Itoa(i) + ".example",
			UID: "uid-example-" + strconv.Itoa(i), Role: "worker", Ready: false, ReadyReason: "Starting",
			ReadyMessage: "initializing", Unschedulable: true, InternalIP: "192.0.2.1", ExternalIP: "192.0.2.2",
			KubeletVersion: "v1.2.3", OSImage: "test", ObservedAt: now.Add(-time.Second)}
	}
	return NodeSnapshot{ClusterID: "example", GeneratedAt: now, Nodes: nodes}
}

func TestNodeFrameRetainsReadinessAndObservationTime(t *testing.T) {
	now := time.Date(2030, 1, 1, 0, 0, 0, 123456789, time.UTC)
	state := exampleNodes(now, 1)
	msg := nodeMessage(state)
	key, buf, err := snapshotDigest(msg)
	if err != nil {
		t.Fatal(err)
	}
	data, err := encodeNodes(publishModeNATS, state, msg, buf)
	if err != nil {
		t.Fatal(err)
	}
	var got collectorv1.NodeSnapshot
	if err := proto.Unmarshal(data, &got); err != nil {
		t.Fatal(err)
	}
	if got.SchemaVersion != "serviceradar.k8s_nodes.v1" || got.GeneratedAt != "2030-01-01T00:00:00.123456789Z" ||
		len(got.Nodes) != 1 || got.NodeCount == nil || *got.NodeCount != 1 {
		t.Fatalf("unexpected nodes: %v", &got)
	}
	node := got.Nodes[0]
	if node.Name != "node-0.example" || node.Ready || !node.Unschedulable || node.ReadyReason != "Starting" ||
		node.ObservedAt != "2029-12-31T23:59:59.123456789Z" || node.KubeletVersion != "v1.2.3" ||
		node.InternalIp != "192.0.2.1" || node.ExternalIp != "192.0.2.2" || node.OsImage != "test" {
		t.Fatalf("unexpected node: %v", node)
	}
	later := exampleNodes(now.Add(time.Hour), 1)
	if next, _, err := snapshotDigest(nodeMessage(later)); err != nil || next != key {
		t.Fatalf("timestamps changed the content digest: %v", err)
	}
	later.Nodes[0].Ready = true
	if next, _, err := snapshotDigest(nodeMessage(later)); err != nil || next == key {
		t.Fatalf("readiness change not detected: %v", err)
	}
}

func TestDistinctNodeTimestampsAreNotCollapsed(t *testing.T) {
	now := time.Unix(1_893_456_000, 0)
	state := exampleNodes(now, 4)
	state.Nodes[0].ObservedAt = now
	state.Nodes[3].ObservedAt = now.Add(time.Second)
	msg := nodeMessage(state)
	data, err := encodeNodes(publishModeNATS, state, msg, nil)
	if err != nil {
		t.Fatal(err)
	}
	var got collectorv1.NodeSnapshot
	if err := proto.Unmarshal(data, &got); err != nil {
		t.Fatal(err)
	}
	if len(got.Nodes) != len(state.Nodes) {
		t.Fatalf("node count: %d", len(got.Nodes))
	}
	for i, n := range got.Nodes {
		expected := state.Nodes[i].ObservedAt.UTC().Format(time.RFC3339Nano)
		if n.ObservedAt != expected {
			t.Fatalf("node %d: got %q, want %q", i, n.ObservedAt, expected)
		}
	}
}

func TestEmptySnapshotsCarryExplicitZeroCounts(t *testing.T) {
	now := time.Date(2030, 1, 1, 0, 0, 0, 0, time.UTC)

	epState := Snapshot{ClusterID: "example", GeneratedAt: now}
	epData, err := encodeEndpoints(publishModeNATS, epState, endpointMessage(epState), nil)
	if err != nil {
		t.Fatal(err)
	}
	var epGot edgev1.K8SPublicEndpointsSnapshotV1
	if err := proto.Unmarshal(epData, &epGot); err != nil {
		t.Fatal(err)
	}
	if epGot.EndpointCount == nil || *epGot.EndpointCount != 0 || len(epGot.Endpoints) != 0 {
		t.Fatalf("expected explicit zero endpoint_count, got %v", &epGot)
	}

	nodeState := NodeSnapshot{ClusterID: "example", GeneratedAt: now}
	nodeData, err := encodeNodes(publishModeNATS, nodeState, nodeMessage(nodeState), nil)
	if err != nil {
		t.Fatal(err)
	}
	var nodeGot collectorv1.NodeSnapshot
	if err := proto.Unmarshal(nodeData, &nodeGot); err != nil {
		t.Fatal(err)
	}
	if nodeGot.NodeCount == nil || *nodeGot.NodeCount != 0 || len(nodeGot.Nodes) != 0 {
		t.Fatalf("expected explicit zero node_count, got %v", &nodeGot)
	}
}

func BenchmarkNodeFrame(b *testing.B) {
	for _, n := range []int{1, 64, 512} {
		state := exampleNodes(time.Unix(1_893_456_000, 0), n)
		b.Run(strconv.Itoa(n), func(b *testing.B) {
			b.ReportAllocs()
			for b.Loop() {
				msg := nodeMessage(state)
				_, buf, err := snapshotDigest(msg)
				if err != nil {
					b.Fatal(err)
				}
				data, err := encodeNodes(publishModeNATS, state, msg, buf)
				if err != nil || len(data) == 0 {
					b.Fatalf("encode: %v", err)
				}
			}
		})
	}
}
