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
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"strconv"
	"strings"

	"github.com/tetratelabs/wazero/api"
)

const (
	pluginTargetPagesSchema       = "serviceradar.plugin_target_pages.v1"
	pluginInputsSchemaV1          = "serviceradar.plugin_inputs.v1"
	pluginTargetDeliveryPaginated = "paginated"
	pluginTargetPageDefaultLimit  = 100
	pluginTargetPageMaxLimit      = 500
	pluginMaxTargetPagesBytes     = 16 * 1024 * 1024
)

var (
	errPluginTargetPagesMalformed   = errors.New("plugin target pages configuration is invalid")
	errPluginTargetPagesUnavailable = errors.New("plugin paginated targets are unavailable")
)

type pluginTargetPagesEnvelope struct {
	Schema string                   `json:"schema"`
	Inputs []pluginTargetInputBlock `json:"inputs"`
}

type pluginTargetInputBlock struct {
	Name       string            `json:"name"`
	Entity     string            `json:"entity,omitempty"`
	Query      string            `json:"query,omitempty"`
	ChunkIndex int               `json:"chunk_index,omitempty"`
	ChunkTotal int               `json:"chunk_total,omitempty"`
	ChunkHash  string            `json:"chunk_hash,omitempty"`
	Delivery   string            `json:"delivery,omitempty"`
	ItemCount  *int              `json:"item_count,omitempty"`
	Items      []json.RawMessage `json:"items"`
}

type pluginTargetPageStore struct {
	all     []json.RawMessage
	byInput map[string][]json.RawMessage
}

type pluginTargetPageRequest struct {
	Cursor    string `json:"cursor,omitempty"`
	Limit     int    `json:"limit,omitempty"`
	InputName string `json:"input_name,omitempty"`
}

type pluginTargetPageResponse struct {
	Cursor     string            `json:"cursor"`
	Limit      int               `json:"limit"`
	Items      []json.RawMessage `json:"items"`
	NextCursor string            `json:"next_cursor"`
	Total      int               `json:"total"`
	HasMore    bool              `json:"has_more"`
}

func (s *pluginTargetPageStore) itemsForInput(inputName string) []json.RawMessage {
	if s == nil {
		return nil
	}
	trimmed := strings.TrimSpace(inputName)
	if trimmed == "" {
		return s.all
	}
	return s.byInput[trimmed]
}

func buildPluginTargetPageStore(inputs []pluginTargetInputBlock) (*pluginTargetPageStore, error) {
	store := &pluginTargetPageStore{
		byInput: make(map[string][]json.RawMessage, len(inputs)),
	}

	total := 0
	for _, input := range inputs {
		name := strings.TrimSpace(input.Name)
		if name == "" {
			return nil, errPluginTargetPagesMalformed
		}
		if input.ItemCount != nil {
			if *input.ItemCount < 0 || *input.ItemCount != len(input.Items) {
				return nil, errPluginTargetPagesMalformed
			}
		}
		total += len(input.Items)
	}
	if total > 0 {
		store.all = make([]json.RawMessage, 0, total)
	}

	for _, input := range inputs {
		name := strings.TrimSpace(input.Name)
		for _, raw := range input.Items {
			compact, err := compactJSONObject(raw)
			if err != nil {
				return nil, errPluginTargetPagesMalformed
			}
			store.all = append(store.all, compact)
			store.byInput[name] = append(store.byInput[name], compact)
		}
	}

	return store, nil
}

func compactJSONObject(raw json.RawMessage) (json.RawMessage, error) {
	trimmed := bytes.TrimSpace(raw)
	if len(trimmed) == 0 || trimmed[0] != '{' {
		return nil, errPluginTargetPagesMalformed
	}
	var buf bytes.Buffer
	if err := json.Compact(&buf, trimmed); err != nil {
		return nil, errPluginTargetPagesMalformed
	}
	return json.RawMessage(buf.Bytes()), nil
}

func fingerprintTargetPagesBytes(raw []byte) string {
	sum := sha256.Sum256(raw)
	return hex.EncodeToString(sum[:])
}

func fingerprintTargetPageStore(store *pluginTargetPageStore) string {
	if store == nil {
		return ""
	}
	h := sha256.New()
	for _, item := range store.all {
		_, _ = h.Write(item)
		_, _ = h.Write([]byte{'\n'})
	}
	return hex.EncodeToString(h.Sum(nil))
}

func parseCompactPluginInputsMetadata(rawParams []byte) ([]pluginTargetInputBlock, bool, error) {
	if len(bytes.TrimSpace(rawParams)) == 0 {
		return nil, false, nil
	}

	var envelope struct {
		Schema string                   `json:"schema"`
		Inputs []pluginTargetInputBlock `json:"inputs"`
	}
	if err := json.Unmarshal(rawParams, &envelope); err != nil {
		return nil, false, nil
	}
	if strings.TrimSpace(envelope.Schema) != pluginInputsSchemaV1 {
		return nil, false, nil
	}

	for _, input := range envelope.Inputs {
		if strings.TrimSpace(input.Name) == "" {
			return nil, true, errPluginTargetPagesMalformed
		}
		if input.ItemCount != nil && *input.ItemCount < 0 {
			return nil, true, errPluginTargetPagesMalformed
		}
	}

	return envelope.Inputs, true, nil
}

func validateTargetPagesAgainstCompactInputs(
	compactInputs []pluginTargetInputBlock,
	hostInputs []pluginTargetInputBlock,
) error {
	if len(compactInputs) == 0 {
		return nil
	}
	if len(compactInputs) != len(hostInputs) {
		return errPluginTargetPagesMalformed
	}
	for i := range compactInputs {
		compact := compactInputs[i]
		host := hostInputs[i]
		if strings.TrimSpace(compact.Name) != strings.TrimSpace(host.Name) {
			return errPluginTargetPagesMalformed
		}
		if compact.ChunkHash != "" && host.ChunkHash != "" && compact.ChunkHash != host.ChunkHash {
			return errPluginTargetPagesMalformed
		}
		if compact.ItemCount != nil && *compact.ItemCount != len(host.Items) {
			return errPluginTargetPagesMalformed
		}
	}
	return nil
}

func (a *pluginAssignment) setTargetPagesFailure(err error, fingerprintInput []byte) error {
	a.targetPages = nil
	a.targetPagesErr = err
	if len(fingerprintInput) > 0 {
		a.targetPagesFingerprint = fingerprintTargetPagesBytes(fingerprintInput)
	}
	return err
}

func (a *pluginAssignment) prepareTargetPages(hostParamsJSON []byte) error {
	// Short-circuit immediately when get_target_page is not granted so legacy
	// assignments incur zero parsing or copying overhead on config refresh.
	if a == nil || !a.Capabilities[pluginCapabilityGetTargetPage] {
		return nil
	}

	compactInputs, isPluginInputsV1, compactErr := parseCompactPluginInputsMetadata(a.ParamsJSON)

	if len(bytes.TrimSpace(hostParamsJSON)) > 0 {
		var header struct {
			Schema string `json:"schema"`
		}
		if err := json.Unmarshal(hostParamsJSON, &header); err == nil && header.Schema == pluginTargetPagesSchema {
			if compactErr != nil {
				return a.setTargetPagesFailure(compactErr, hostParamsJSON)
			}
			if len(hostParamsJSON) > pluginMaxTargetPagesBytes {
				return a.setTargetPagesFailure(errPluginTargetPagesMalformed, hostParamsJSON)
			}

			var envelope pluginTargetPagesEnvelope
			if err := json.Unmarshal(hostParamsJSON, &envelope); err != nil {
				return a.setTargetPagesFailure(errPluginTargetPagesMalformed, hostParamsJSON)
			}

			store, err := buildPluginTargetPageStore(envelope.Inputs)
			if err != nil {
				return a.setTargetPagesFailure(err, hostParamsJSON)
			}
			if isPluginInputsV1 {
				if err := validateTargetPagesAgainstCompactInputs(compactInputs, envelope.Inputs); err != nil {
					return a.setTargetPagesFailure(err, hostParamsJSON)
				}
			}

			a.targetPages = store
			a.targetPagesErr = nil
			a.targetPagesFingerprint = fingerprintTargetPageStore(store)
			return nil
		}
	}

	if !isPluginInputsV1 {
		return nil
	}
	if compactErr != nil {
		return a.setTargetPagesFailure(compactErr, a.ParamsJSON)
	}

	store, hasPaginatedMarker, err := parseInlinePluginInputsStore(compactInputs)
	if err != nil {
		return a.setTargetPagesFailure(err, a.ParamsJSON)
	}
	if store == nil {
		return nil
	}

	a.targetPages = store
	a.targetPagesErr = nil
	// Only construct stripped ParamsJSON when inline items must be externalized
	// out of get_config (either exceeding pluginMaxPayloadBytes or marked paginated).
	if len(a.ParamsJSON) > pluginMaxPayloadBytes || hasPaginatedMarker {
		if externalized := stripInlineItemsFromPluginInputs(a.ParamsJSON); len(externalized) > 0 {
			a.ParamsJSON = externalized
			a.targetPagesFingerprint = fingerprintTargetPageStore(store)
		}
	}
	return nil
}

func parseInlinePluginInputsStore(inputs []pluginTargetInputBlock) (*pluginTargetPageStore, bool, error) {
	if len(inputs) == 0 {
		return nil, false, nil
	}

	hasPaginatedMarker := false
	hasItems := false
	for _, input := range inputs {
		isPaginated := strings.EqualFold(strings.TrimSpace(input.Delivery), pluginTargetDeliveryPaginated)
		if isPaginated {
			hasPaginatedMarker = true
		}
		if len(input.Items) > 0 {
			hasItems = true
			if input.ItemCount != nil && *input.ItemCount != len(input.Items) {
				return nil, hasPaginatedMarker, errPluginTargetPagesMalformed
			}
		} else if isPaginated && input.ItemCount != nil && *input.ItemCount > 0 {
			// Compact params advertise externalized targets, but no host target
			// envelope arrived: fail closed instead of returning an empty feed.
			return nil, true, errPluginTargetPagesUnavailable
		}
	}

	if !hasItems && !hasPaginatedMarker {
		return nil, false, nil
	}

	store, err := buildPluginTargetPageStore(inputs)
	if err != nil {
		return nil, hasPaginatedMarker, err
	}
	return store, hasPaginatedMarker, nil
}

func stripInlineItemsFromPluginInputs(rawParams []byte) []byte {
	var root map[string]any
	if err := json.Unmarshal(rawParams, &root); err != nil {
		return nil
	}
	rawInputs, ok := root["inputs"].([]any)
	if !ok {
		return nil
	}

	strippedInputs := make([]any, 0, len(rawInputs))
	for _, entry := range rawInputs {
		inputMap, ok := entry.(map[string]any)
		if !ok {
			strippedInputs = append(strippedInputs, entry)
			continue
		}
		cloned := make(map[string]any, len(inputMap)+2)
		for k, v := range inputMap {
			cloned[k] = v
		}
		if items, ok := inputMap["items"].([]any); ok {
			cloned["item_count"] = len(items)
		}
		cloned["items"] = []any{}
		cloned["delivery"] = pluginTargetDeliveryPaginated
		strippedInputs = append(strippedInputs, cloned)
	}

	root["inputs"] = strippedInputs
	encoded, err := json.Marshal(root)
	if err != nil {
		return nil
	}
	return encoded
}

func (e *pluginExecution) resolveTargetPageStore() (*pluginTargetPageStore, error) {
	if e == nil {
		return nil, nil
	}
	if e.assignment != nil {
		if e.assignment.targetPagesErr != nil {
			return nil, e.assignment.targetPagesErr
		}
		if e.assignment.targetPages != nil {
			return e.assignment.targetPages, nil
		}
	}
	inputs, isPluginInputsV1, err := parseCompactPluginInputsMetadata(e.configJSON)
	if err != nil {
		return nil, err
	}
	if !isPluginInputsV1 {
		return nil, nil
	}
	store, _, err := parseInlinePluginInputsStore(inputs)
	if err != nil {
		return nil, err
	}
	return store, nil
}

func (e *pluginExecution) hostGetTargetPage(
	_ context.Context,
	mod api.Module,
	reqPtr, reqLen, respPtr, respLen uint32,
) int32 {
	if !e.hasCapability(pluginCapabilityGetTargetPage) {
		return pluginErrDenied
	}

	var req pluginTargetPageRequest
	if reqLen > 0 {
		if reqLen > pluginMaxPayloadBytes {
			return pluginErrTooLarge
		}
		reqBytes, ok := readMemory(mod, reqPtr, reqLen)
		if !ok {
			return pluginErrInvalid
		}
		if err := json.Unmarshal(reqBytes, &req); err != nil {
			return pluginErrInvalid
		}
	}

	if req.Limit < 0 {
		return pluginErrInvalid
	}
	limit := clampPluginTargetPageLimit(req.Limit)

	store, storeErr := e.resolveTargetPageStore()
	if storeErr != nil {
		return pluginErrInternal
	}
	items := store.itemsForInput(req.InputName)
	total := len(items)

	offset, ok := parseTargetPageCursor(req.Cursor, total)
	if !ok {
		return pluginErrInvalid
	}

	maxRespBytes := int(respLen)
	if maxRespBytes > pluginMaxPayloadBytes {
		maxRespBytes = pluginMaxPayloadBytes
	}

	respBytes, errCode := encodeBoundedTargetPageResponse(items, offset, limit, total, maxRespBytes)
	if errCode != pluginErrOK {
		return errCode
	}
	if !writeMemory(mod, respPtr, respBytes) {
		return pluginErrInvalid
	}

	return int32(len(respBytes))
}

// encodeBoundedTargetPageResponse packs the maximal prefix of items[offset:end]
// (at least 1 item when items remain) whose full serialized JSON response fits
// within maxRespBytes. This ensures a large requested page can always be
// fetched in smaller increments rather than stalling, while returning
// pluginErrTooLarge if even a single item (or empty envelope) does not fit.
func encodeBoundedTargetPageResponse(
	items []json.RawMessage,
	offset int,
	limit int,
	total int,
	maxRespBytes int,
) ([]byte, int32) {
	end := offset + limit
	if end > total {
		end = total
	}

	if offset >= end {
		respBytes, err := json.Marshal(pluginTargetPageResponse{
			Cursor:     strconv.Itoa(offset),
			Limit:      limit,
			Items:      []json.RawMessage{},
			NextCursor: "",
			Total:      total,
			HasMore:    false,
		})
		if err != nil {
			return nil, pluginErrInternal
		}
		if len(respBytes) > maxRespBytes {
			return nil, pluginErrTooLarge
		}
		return respBytes, pluginErrOK
	}

	// Reserve worst-case envelope overhead (has_more=true with max-width next_cursor)
	// while scanning item lengths, then verify the exact marshaled payload.
	envelopeBytes, err := json.Marshal(pluginTargetPageResponse{
		Cursor:     strconv.Itoa(offset),
		Limit:      limit,
		Items:      []json.RawMessage{},
		NextCursor: strconv.Itoa(total),
		Total:      total,
		HasMore:    true,
	})
	if err != nil {
		return nil, pluginErrInternal
	}
	baseEnvelopeLen := len(envelopeBytes)

	packed := 0
	itemsBytes := 0
	for i := offset; i < end; i++ {
		nextBytes := itemsBytes + len(items[i])
		if packed > 0 {
			nextBytes++ // comma separator
		}
		if baseEnvelopeLen+nextBytes > maxRespBytes {
			if packed == 0 {
				// Re-check exact envelope for single-item page (e.g., last item where has_more=false).
				singleResp, singleErr := marshalTargetPageSlice(items, offset, offset+1, limit, total)
				if singleErr != nil {
					return nil, pluginErrInternal
				}
				if len(singleResp) <= maxRespBytes {
					return singleResp, pluginErrOK
				}
				return nil, pluginErrTooLarge
			}
			break
		}
		itemsBytes = nextBytes
		packed++
	}

	respBytes, err := marshalTargetPageSlice(items, offset, offset+packed, limit, total)
	if err != nil {
		return nil, pluginErrInternal
	}
	if len(respBytes) > maxRespBytes {
		return nil, pluginErrTooLarge
	}
	return respBytes, pluginErrOK
}

func marshalTargetPageSlice(
	items []json.RawMessage,
	offset int,
	end int,
	limit int,
	total int,
) ([]byte, error) {
	hasMore := end < total
	nextCursor := ""
	if hasMore {
		nextCursor = strconv.Itoa(end)
	}
	pageItems := make([]json.RawMessage, 0, end-offset)
	if offset < end {
		pageItems = append(pageItems, items[offset:end]...)
	}
	return json.Marshal(pluginTargetPageResponse{
		Cursor:     strconv.Itoa(offset),
		Limit:      limit,
		Items:      pageItems,
		NextCursor: nextCursor,
		Total:      total,
		HasMore:    hasMore,
	})
}

func clampPluginTargetPageLimit(requested int) int {
	if requested <= 0 {
		return pluginTargetPageDefaultLimit
	}
	if requested > pluginTargetPageMaxLimit {
		return pluginTargetPageMaxLimit
	}
	return requested
}

func parseTargetPageCursor(cursor string, total int) (int, bool) {
	if cursor == "" {
		return 0, true
	}
	if strings.TrimSpace(cursor) != cursor {
		return 0, false
	}
	for i := 0; i < len(cursor); i++ {
		if cursor[i] < '0' || cursor[i] > '9' {
			return 0, false
		}
	}
	offset, err := strconv.Atoi(cursor)
	if err != nil || offset < 0 {
		return 0, false
	}
	if offset == 0 {
		return 0, true
	}
	if offset >= total {
		return 0, false
	}
	return offset, true
}
