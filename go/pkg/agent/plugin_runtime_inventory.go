/*
 * Copyright 2026 Carver Automation Corporation.
 *
 * Licensed under the Apache License, Version 2.0 (the "License");
 * you may not use this file except in compliance with the License.
 * You may obtain a copy of the License at
 *
 *     http://www.apache.org/licenses/LICENSE-2.0
 *
 * Unless required by applicable law or agreed to in writing, software
 * distributed under the License is distributed on an "AS IS" BASIS,
 * WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
 * See the License for the specific language governing permissions and
 * limitations under the License.
 */

package agent

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"strings"
	"time"

	"github.com/tetratelabs/wazero/api"
)

const (
	pluginInventoryBatchMaxItems          = 256
	pluginInventoryCameraDescriptorSchema = "serviceradar.camera_descriptor.v1"
	pluginInventoryBatchServiceType       = "plugin-inventory-batch"
)

var (
	errPluginInventoryMissingDescriptors = errors.New("plugin inventory batch missing camera_descriptors")
	errPluginInventoryInvalidPayload     = errors.New("plugin inventory batch invalid payload")
	errPluginInventoryBatchUnavailable   = errors.New("plugin inventory batch spool or grant unavailable")
	errPluginInventoryBatchTooLarge      = errors.New("plugin inventory batch exceeds durable record body bound")
)

// PluginSignalInventoryBatch captures one plugin-emitted camera/inventory
// descriptor batch with host-stamped authoritative provenance.
type PluginSignalInventoryBatch struct {
	AssignmentID      string
	PluginID          string
	PluginName        string
	PackageID         string
	PackageVersion    string
	ContentHash       string
	Generation        string
	CameraDescriptors []json.RawMessage
	ObservedAt        time.Time
}

type pluginInventoryBatchJSON struct {
	Schema            string            `json:"schema"`
	ObservedAt        string            `json:"observed_at"`
	CameraDescriptors []json.RawMessage `json:"camera_descriptors"`
}

func (e *pluginExecution) hostEmitInventoryBatch(_ context.Context, mod api.Module, ptr, size uint32) int32 {
	if !e.hasCapability(pluginCapabilityEmitInventoryBatch) {
		return pluginErrDenied
	}
	if size == 0 {
		return pluginErrInvalid
	}
	if size > pluginMaxPayloadBytes {
		return pluginErrTooLarge
	}

	payload, ok := readMemory(mod, ptr, size)
	if !ok {
		return pluginErrInvalid
	}
	if len(payload) > pluginMaxPayloadBytes {
		return pluginErrTooLarge
	}

	signal, err := decodePluginInventoryBatch(payload, e.assignment, e.moduleContentHash)
	if err != nil {
		e.manager.logger.Warn().
			Err(err).
			Str("assignment_id", e.assignment.AssignmentID).
			Str("plugin_id", e.assignment.PluginID).
			Msg("Rejected plugin inventory batch payload")
		return pluginErrInvalid
	}

	if e.manager.admitInventoryBatch == nil {
		return pluginErrInternal
	}
	if err := e.manager.admitInventoryBatch(signal); err != nil {
		e.manager.logger.Warn().
			Err(err).
			Str("assignment_id", signal.AssignmentID).
			Str("plugin_id", signal.PluginID).
			Msg("Plugin inventory batch admission failed")
		if errors.Is(err, errPluginInventoryBatchTooLarge) {
			return pluginErrTooLarge
		}
		return pluginErrInternal
	}

	return pluginErrOK
}

func decodePluginInventoryBatch(
	payload []byte,
	assignment *pluginAssignment,
	moduleContentHash string,
) (PluginSignalInventoryBatch, error) {
	if assignment == nil || strings.TrimSpace(assignment.AssignmentID) == "" {
		return PluginSignalInventoryBatch{}, fmt.Errorf("%w: missing host assignment provenance", errPluginInventoryInvalidPayload)
	}

	decoder := json.NewDecoder(bytes.NewReader(payload))
	decoder.UseNumber()

	var batch pluginInventoryBatchJSON
	if err := decoder.Decode(&batch); err != nil {
		return PluginSignalInventoryBatch{}, fmt.Errorf("%w: %w", errPluginInventoryInvalidPayload, err)
	}
	if _, err := decoder.Token(); !errors.Is(err, io.EOF) {
		return PluginSignalInventoryBatch{}, fmt.Errorf("%w: trailing data after batch", errPluginInventoryInvalidPayload)
	}

	if schema := strings.TrimSpace(batch.Schema); schema != "" && schema != pluginInventoryCameraDescriptorSchema {
		return PluginSignalInventoryBatch{}, fmt.Errorf("%w: unsupported schema %q", errPluginInventoryInvalidPayload, schema)
	}

	if len(batch.CameraDescriptors) == 0 {
		return PluginSignalInventoryBatch{}, errPluginInventoryMissingDescriptors
	}
	if len(batch.CameraDescriptors) > pluginInventoryBatchMaxItems {
		return PluginSignalInventoryBatch{}, fmt.Errorf(
			"%w: too many camera descriptors: %d",
			errPluginInventoryInvalidPayload,
			len(batch.CameraDescriptors),
		)
	}

	descriptors := make([]json.RawMessage, 0, len(batch.CameraDescriptors))
	for i, raw := range batch.CameraDescriptors {
		trimmed := bytes.TrimSpace(raw)
		if len(trimmed) == 0 || trimmed[0] != '{' || !json.Valid(trimmed) {
			return PluginSignalInventoryBatch{}, fmt.Errorf(
				"%w: camera_descriptors[%d] must be a JSON object",
				errPluginInventoryInvalidPayload,
				i,
			)
		}
		descriptors = append(descriptors, append(json.RawMessage(nil), trimmed...))
	}

	observedAt := time.Now().UTC()
	if rawObserved := strings.TrimSpace(batch.ObservedAt); rawObserved != "" {
		if parsed, err := time.Parse(time.RFC3339Nano, rawObserved); err == nil {
			observedAt = parsed.UTC()
		}
	}

	contentHash := strings.TrimSpace(moduleContentHash)
	if contentHash == "" {
		contentHash = strings.TrimSpace(assignment.ContentHash)
	}

	// Provenance is exclusively host-authored from the assignment record and
	// loaded module digest; guest-supplied provenance claims are never read.
	return PluginSignalInventoryBatch{
		AssignmentID:      strings.TrimSpace(assignment.AssignmentID),
		PluginID:          strings.TrimSpace(assignment.PluginID),
		PluginName:        strings.TrimSpace(assignment.Name),
		PackageID:         strings.TrimSpace(assignment.PackageID),
		PackageVersion:    strings.TrimSpace(assignment.Version),
		ContentHash:       contentHash,
		Generation:        strings.TrimSpace(assignment.generation),
		CameraDescriptors: descriptors,
		ObservedAt:        observedAt,
	}, nil
}
