package sdk

import (
	"encoding/json"
	"testing"
)

func TestEmitCameraDescriptorsSerializesBatchEnvelope(t *testing.T) {
	type syntheticDescriptor struct {
		DeviceUID    string `json:"device_uid"`
		Vendor       string `json:"vendor"`
		CameraID     string `json:"camera_id"`
		SourceOrigin string `json:"source_origin"`
	}

	var captured []byte
	emitInventoryBatchHook = func(payload []byte) error {
		captured = append([]byte(nil), payload...)
		return nil
	}
	t.Cleanup(func() { emitInventoryBatchHook = nil })

	err := EmitCameraDescriptors([]syntheticDescriptor{
		{
			DeviceUID:    "sr:cam-001",
			Vendor:       "axis",
			CameraID:     "cam-001",
			SourceOrigin: "rtsp://192.0.2.10:554",
		},
		{
			DeviceUID:    "sr:cam-002",
			Vendor:       "axis",
			CameraID:     "cam-002",
			SourceOrigin: "rtsp://192.0.2.11:554",
		},
	})
	if err != nil {
		t.Fatalf("EmitCameraDescriptors returned error: %v", err)
	}

	var decoded struct {
		Schema            string                `json:"schema"`
		CameraDescriptors []syntheticDescriptor `json:"camera_descriptors"`
	}
	if err := json.Unmarshal(captured, &decoded); err != nil {
		t.Fatalf("unmarshal payload: %v", err)
	}
	if decoded.Schema != CameraDescriptorSchemaV1 {
		t.Fatalf("schema = %q, want %q", decoded.Schema, CameraDescriptorSchemaV1)
	}
	if len(decoded.CameraDescriptors) != 2 {
		t.Fatalf("camera_descriptors = %d, want 2", len(decoded.CameraDescriptors))
	}
	if decoded.CameraDescriptors[0].SourceOrigin != "rtsp://192.0.2.10:554" {
		t.Fatalf("first descriptor source_origin = %q", decoded.CameraDescriptors[0].SourceOrigin)
	}
}

func TestEmitCameraDescriptorsRejectsEmptyBatch(t *testing.T) {
	if err := EmitCameraDescriptors([]map[string]any{}); err == nil {
		t.Fatal("expected error for empty camera descriptor slice")
	}
}
