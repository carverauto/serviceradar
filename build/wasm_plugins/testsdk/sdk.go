package sdk

import (
	"encoding/json"
	"errors"
)

const (
	SignalSchemaSignalTypeEvent      = "event"
	SignalSchemaPayloadKindOCSFEvent = "ocsf_event"
	CameraDescriptorSchemaV1         = "serviceradar.camera_descriptor.v1"
)

var errEmptyInventoryBatch = errors.New("inventory batch requires at least one camera descriptor")

// SignalSchemaRef exactly mirrors the package-managed display reference in the
// SDK pinned in go/cmd/wasm-plugins/axis/go.mod. The rest of this file is the smallest
// compile-only surface needed to build the real plugin signal_schema.go files.
type SignalSchemaRef struct {
	ProducerID             string
	ProducerVersion        string
	SchemaID               string
	SchemaVersion          string
	DisplayContractID      string
	DisplayContractVersion string
	DisplayContract        string
	SignalType             string
	PayloadKind            string
}

type OCSFEvent struct {
	Unmapped map[string]any
}

type TelemetryRecord struct{}

func NewOCSFTelemetryRecord(OCSFEvent) TelemetryRecord {
	return TelemetryRecord{}
}

func (record TelemetryRecord) WithSignalSchemaRef(SignalSchemaRef) TelemetryRecord {
	return record
}

type TelemetrySource struct {
	SourceType     string
	SourceInstance string
}

type TelemetryBatch struct {
	Source  TelemetrySource
	Records []TelemetryRecord
}

func EmitTelemetry(TelemetryBatch) error {
	return nil
}

// InventoryBatch is the JSON ABI payload accepted by env.emit_inventory_batch.
type InventoryBatch struct {
	Schema            string `json:"schema,omitempty"`
	ObservedAt        string `json:"observed_at,omitempty"`
	CameraDescriptors []any  `json:"camera_descriptors"`
}

// Serialize returns the env.emit_inventory_batch JSON payload.
func (b InventoryBatch) Serialize() ([]byte, error) {
	if len(b.CameraDescriptors) == 0 {
		return nil, errEmptyInventoryBatch
	}
	if b.Schema == "" {
		b.Schema = CameraDescriptorSchemaV1
	}
	return json.Marshal(b)
}

var emitInventoryBatchHook func([]byte) error

// EmitCameraDescriptors serializes a bounded batch of camera descriptors for
// env.emit_inventory_batch and passes it to the host transport.
func EmitCameraDescriptors[T any](descriptors []T) error {
	if len(descriptors) == 0 {
		return errEmptyInventoryBatch
	}
	items := make([]any, len(descriptors))
	for i := range descriptors {
		items[i] = descriptors[i]
	}
	payload, err := (InventoryBatch{
		Schema:            CameraDescriptorSchemaV1,
		CameraDescriptors: items,
	}).Serialize()
	if err != nil {
		return err
	}
	if emitInventoryBatchHook != nil {
		return emitInventoryBatchHook(payload)
	}
	return nil
}

type Logger struct{}

func (Logger) Warn(string) {}

var Log Logger
