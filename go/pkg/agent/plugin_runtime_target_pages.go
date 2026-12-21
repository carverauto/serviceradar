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

var errPluginTargetPagesMalformed = errors.New("plugin target pages configuration is invalid")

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
	ItemCount  int               `json:"item_count,omitempty"`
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
			if name != "" {
				store.byInput[name] = append(store.byInput[name], compact)
			}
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

func (a *pluginAssignment) prepareTargetPages(hostParamsJSON []byte) error {
	if a == nil {
		return nil
	}

	if len(bytes.TrimSpace(hostParamsJSON)) > 0 {
		var header struct {
			Schema string `json:"schema"`
		}
		if err := json.Unmarshal(hostParamsJSON, &header); err == nil && header.Schema == pluginTargetPagesSchema {
			if len(hostParamsJSON) > pluginMaxTargetPagesBytes {
				a.targetPages = nil
				a.targetPagesFingerprint = fingerprintTargetPagesBytes(hostParamsJSON)
				return errPluginTargetPagesMalformed
			}

			var envelope pluginTargetPagesEnvelope
			if err := json.Unmarshal(hostParamsJSON, &envelope); err != nil {
				a.targetPages = nil
				a.targetPagesFingerprint = fingerprintTargetPagesBytes(hostParamsJSON)
				return errPluginTargetPagesMalformed
			}

			store, err := buildPluginTargetPageStore(envelope.Inputs)
			if err != nil {
				a.targetPages = nil
				a.targetPagesFingerprint = fingerprintTargetPagesBytes(hostParamsJSON)
				return err
			}

			a.targetPages = store
			a.targetPagesFingerprint = fingerprintTargetPageStore(store)
			return nil
		}
	}

	if len(bytes.TrimSpace(a.ParamsJSON)) == 0 {
		return nil
	}

	store, externalizedParams, hasPaginatedMarker, ok := parseInlinePluginInputsForTargetPages(a.ParamsJSON)
	if !ok {
		return nil
	}

	a.targetPages = store
	if a.Capabilities[pluginCapabilityGetTargetPage] &&
		(len(a.ParamsJSON) > pluginMaxPayloadBytes || hasPaginatedMarker) &&
		len(externalizedParams) > 0 {
		a.ParamsJSON = externalizedParams
		a.targetPagesFingerprint = fingerprintTargetPageStore(store)
	}
	return nil
}

func parseInlinePluginInputsForTargetPages(rawParams []byte) (*pluginTargetPageStore, []byte, bool, bool) {
	var envelope struct {
		Schema string                   `json:"schema"`
		Inputs []pluginTargetInputBlock `json:"inputs"`
	}
	if err := json.Unmarshal(rawParams, &envelope); err != nil {
		return nil, nil, false, false
	}
	if envelope.Schema != pluginInputsSchemaV1 && len(envelope.Inputs) == 0 {
		return nil, nil, false, false
	}

	hasPaginatedMarker := false
	hasItems := false
	for _, input := range envelope.Inputs {
		if strings.EqualFold(strings.TrimSpace(input.Delivery), pluginTargetDeliveryPaginated) {
			hasPaginatedMarker = true
		}
		if len(input.Items) > 0 {
			hasItems = true
		}
	}
	if !hasItems && !hasPaginatedMarker {
		return nil, nil, false, false
	}

	store, err := buildPluginTargetPageStore(envelope.Inputs)
	if err != nil {
		return nil, nil, false, false
	}

	var externalized []byte
	if hasItems {
		externalized = stripInlineItemsFromPluginInputs(rawParams)
	}
	return store, externalized, hasPaginatedMarker, true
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

func (e *pluginExecution) resolveTargetPageStore() *pluginTargetPageStore {
	if e == nil {
		return nil
	}
	if e.assignment != nil && e.assignment.targetPages != nil {
		return e.assignment.targetPages
	}
	if len(bytes.TrimSpace(e.configJSON)) == 0 {
		return nil
	}
	store, _, _, ok := parseInlinePluginInputsForTargetPages(e.configJSON)
	if !ok {
		return nil
	}
	return store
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

	store := e.resolveTargetPageStore()
	items := store.itemsForInput(req.InputName)
	total := len(items)

	offset, ok := parseTargetPageCursor(req.Cursor, total)
	if !ok {
		return pluginErrInvalid
	}

	end := offset + limit
	if end > total {
		end = total
	}

	pageItems := make([]json.RawMessage, 0, end-offset)
	if offset < end {
		pageItems = append(pageItems, items[offset:end]...)
	}

	hasMore := end < total
	nextCursor := ""
	if hasMore {
		nextCursor = strconv.Itoa(end)
	}

	resp := pluginTargetPageResponse{
		Cursor:     strconv.Itoa(offset),
		Limit:      limit,
		Items:      pageItems,
		NextCursor: nextCursor,
		Total:      total,
		HasMore:    hasMore,
	}

	respBytes, err := json.Marshal(resp)
	if err != nil {
		return pluginErrInternal
	}
	if len(respBytes) > pluginMaxPayloadBytes || len(respBytes) > int(respLen) {
		return pluginErrTooLarge
	}
	if !writeMemory(mod, respPtr, respBytes) {
		return pluginErrInvalid
	}

	return int32(len(respBytes))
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
