package k8sinventory

import (
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"time"

	collectorv1 "github.com/carverauto/serviceradar/proto/collector/v1"
	edgev1 "github.com/carverauto/serviceradar/proto/edge/v1"
	"google.golang.org/protobuf/proto"
)

const (
	endpointSchema = "serviceradar.k8s_public_endpoints.v1"
	nodeSchema     = "serviceradar.k8s_nodes.v1"
)

func marshalSnapshot(buf []byte, msg proto.Message) ([]byte, error) {
	return proto.MarshalOptions{Deterministic: true}.MarshalAppend(buf, msg)
}

// Clocks are only filled after comparing this content with the last publish.
// Stable ordering includes maps, so annotation ordering cannot cause a resend.
func snapshotDigest(msg proto.Message) (string, []byte, error) {
	raw, err := marshalSnapshot(nil, msg)
	if err != nil {
		return "", nil, err
	}
	sum := sha256.Sum256(raw)
	return hex.EncodeToString(sum[:]), raw[:0], nil
}

func endpointMessage(s Snapshot) *edgev1.K8SPublicEndpointsSnapshotV1 {
	return &edgev1.K8SPublicEndpointsSnapshotV1{
		SchemaVersion:    endpointSchema,
		ClusterId:        s.ClusterID,
		Endpoints:        mapRecords(s.Endpoints, fillEndpoint),
		CorrelationHints: mapRecords(s.Hints, fillCorrelationHint),
		EndpointCount:    proto.Uint32(uint32(len(s.Endpoints))),
	}
}

func nodeMessage(s NodeSnapshot) *collectorv1.NodeSnapshot {
	return &collectorv1.NodeSnapshot{
		SchemaVersion: nodeSchema, ClusterId: s.ClusterID,
		Nodes:     mapRecords(s.Nodes, fillNodeInventory),
		NodeCount: proto.Uint32(uint32(len(s.Nodes))),
	}
}

// The inventory builder observes the whole snapshot at one instant. Keep
// formatting local to the frame, including when rows carry different clocks.
type snapshotClock struct {
	instant time.Time
	text    string
}

func (c *snapshotClock) stamp(t time.Time) string {
	if c.text == "" || !c.instant.Equal(t) {
		c.instant = t
		c.text = t.UTC().Format(time.RFC3339Nano)
	}
	return c.text
}

func encodeEndpoints(mode string, s Snapshot, msg *edgev1.K8SPublicEndpointsSnapshotV1, buf []byte) ([]byte, error) {
	// The local agent spool and operator stdout are distinct from JetStream.
	if mode == publishModeAgentSpool || mode == publishModeStdout {
		return json.Marshal(s)
	}
	var clock snapshotClock
	msg.GeneratedAt = clock.stamp(s.GeneratedAt)
	for i, ep := range msg.Endpoints {
		ep.ObservedAt = clock.stamp(s.Endpoints[i].ObservedAt)
	}
	return marshalSnapshot(buf, msg)
}

func encodeNodes(mode string, s NodeSnapshot, msg *collectorv1.NodeSnapshot, buf []byte) ([]byte, error) {
	if mode == publishModeStdout {
		return json.Marshal(s)
	}
	var clock snapshotClock
	msg.GeneratedAt = clock.stamp(s.GeneratedAt)
	for i, node := range msg.Nodes {
		node.ObservedAt = clock.stamp(s.Nodes[i].ObservedAt)
	}
	return marshalSnapshot(buf, msg)
}

// Allocate one backing array for the protobuf messages in each repeated field.
func mapRecords[A, B any](rows []A, fill func(*B, *A)) []*B {
	if len(rows) == 0 {
		return nil
	}
	messages := make([]B, len(rows))
	refs := make([]*B, len(rows))
	for i := range rows {
		refs[i] = &messages[i]
		fill(refs[i], &rows[i])
	}
	return refs
}

func fillEndpoint(dst *edgev1.K8SPublicEndpointV1, src *Endpoint) {
	dst.ClusterId = src.ClusterID
	dst.Ip = src.IP
	dst.Hostname = src.Hostname
	dst.Port = src.Port
	dst.Protocol = src.Protocol
	dst.ExposureClass = string(src.ExposureClass)
	dst.ExternalTrafficPolicy = src.ExternalTrafficPolicy
	dst.MetallbPool = src.MetalLBPool
	dst.LoadBalancerIpMode = src.LoadBalancerIPMode
	dst.Namespace = src.Namespace
	dst.ServiceName = src.ServiceName
	dst.ServiceUid = src.ServiceUID
	dst.GatewayName = src.GatewayName
	dst.GatewayClass = src.GatewayClass
	dst.ListenerName = src.ListenerName
	dst.RouteKind = src.RouteKind
	dst.RouteName = src.RouteName
	dst.BackendRefs = mapRecords(src.BackendRefs, fillBackendRef)
	dst.EndpointTargets = mapRecords(src.EndpointTargets, fillEndpointTarget)
	dst.ServiceTargetPort = src.ServiceTargetPort
	dst.ServiceTargetName = src.ServiceTargetName
	dst.Annotations = src.Annotations
}

func fillBackendRef(dst *edgev1.K8SBackendRefV1, src *BackendRef) {
	dst.Group = src.Group
	dst.Kind = src.Kind
	dst.Namespace = src.Namespace
	dst.Name = src.Name
	dst.Port = src.Port
	dst.Weight = src.Weight
}

func fillEndpointTarget(dst *edgev1.K8SEndpointTargetV1, src *EndpointTarget) {
	dst.Ip = src.IP
	dst.Port = src.Port
	dst.Protocol = src.Protocol
	dst.PodNamespace = src.PodNamespace
	dst.PodName = src.PodName
	dst.NodeName = src.NodeName
	dst.Ready = src.Ready
}

func fillCorrelationHint(dst *edgev1.K8SCorrelationHintV1, src *CorrelationHint) {
	dst.PublicIp = src.PublicIP
	dst.PublicHostname = src.PublicHostname
	dst.PublicPort = src.PublicPort
	dst.Protocol = src.Protocol
	dst.BackendIp = src.BackendIP
	dst.BackendPort = src.BackendPort
	dst.PodNamespace = src.PodNamespace
	dst.PodName = src.PodName
	dst.NodeName = src.NodeName
	dst.Namespace = src.Namespace
	dst.ServiceName = src.ServiceName
	dst.GatewayName = src.GatewayName
	dst.RouteKind = src.RouteKind
	dst.RouteName = src.RouteName
	dst.ExposureClass = string(src.Exposure)
}

func fillNodeInventory(dst *collectorv1.Node, src *NodeInventory) {
	dst.ClusterId = src.ClusterID
	dst.Name = src.Name
	dst.Uid = src.UID
	dst.Role = src.Role
	dst.Ready = src.Ready
	dst.ReadyReason = src.ReadyReason
	dst.ReadyMessage = src.ReadyMessage
	dst.Unschedulable = src.Unschedulable
	dst.InternalIp = src.InternalIP
	dst.ExternalIp = src.ExternalIP
	dst.KubeletVersion = src.KubeletVersion
	dst.OsImage = src.OSImage
}
