package trivysidecar

import (
	"errors"
	"time"

	"github.com/carverauto/serviceradar/go/pkg/telemetryfields"
)

var errInvalidReport = errors.New("invalid report fields")

// encodeReport converts the compact Kubernetes document directly to OTLP.
// The service constructs this payload once, outside its publish retry loop.
func encodeReport(e Envelope) ([]byte, error) {
	fields := map[string]any{
		"event_id":         e.EventID,
		"cluster_id":       e.ClusterID,
		"report_kind":      e.ReportKind,
		"api_version":      e.APIVersion,
		"name":             e.Name,
		"uid":              e.UID,
		"resource_version": e.ResourceVersion,
		"report":           e.Report,
		"observed_at":      e.ObservedAt.UTC().Format(time.RFC3339Nano),
	}
	if e.Namespace != "" {
		fields["namespace"] = e.Namespace
	}
	if len(e.Summary) != 0 {
		fields["summary"] = e.Summary
	}
	if v := e.OwnerRef; v != nil {
		fields["owner_ref"] = nonEmptyFields(map[string]any{
			"kind": v.Kind,
			"name": v.Name,
			"uid":  v.UID,
		})
	}
	if v := e.Correlation; v != nil {
		fields["correlation"] = nonEmptyFields(map[string]any{
			"agent_id":           v.AgentID,
			"device_uid":         v.DeviceUID,
			"resource_kind":      v.ResourceKind,
			"resource_name":      v.ResourceName,
			"resource_namespace": v.ResourceNamespace,
			"container_name":     v.ContainerName,
			"owner_kind":         v.OwnerKind,
			"owner_name":         v.OwnerName,
			"owner_uid":          v.OwnerUID,
			"pod_name":           v.PodName,
			"pod_namespace":      v.PodNamespace,
			"pod_uid":            v.PodUID,
			"pod_ip":             v.PodIP,
			"host_ip":            v.HostIP,
			"node_name":          v.NodeName,
		})
	}

	raw, ok := telemetryfields.Marshal(fields)
	if !ok {
		return nil, errInvalidReport
	}
	return raw, nil
}

func nonEmptyFields(values map[string]any) map[string]any {
	for key, value := range values {
		if value == "" {
			delete(values, key)
		}
	}
	return values
}
