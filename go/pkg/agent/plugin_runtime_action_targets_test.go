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
	"encoding/json"
	"fmt"
	"strings"
	"testing"

	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"

	"github.com/carverauto/serviceradar/go/pkg/logger"
	"github.com/carverauto/serviceradar/proto"
)

func TestActionTargetItemsExternalizedForGetTargetPageOver2MiB(t *testing.T) {
	t.Parallel()

	const totalTargets = 1000
	pad := strings.Repeat("m", 2200)
	items := make([]map[string]any, totalTargets)
	for i := range items {
		items[i] = map[string]any{
			"uid": fmt.Sprintf("sr:00000000-0000-4000-8000-%012d", i+1),
			"fields": map[string]any{
				"metadata.integration_id": fmt.Sprintf("opentext-nom:v1:nom-lab:device:%d", i+1),
				"metadata.source_metadata": map[string]any{
					"instance_id": "nom-lab",
					"driver_name": "Arista EOS",
					"padding":     pad,
				},
			},
		}
	}

	invocationPayload, err := json.Marshal(map[string]any{
		"action_id":    "opentext-nom.config.sync",
		"input_values": map[string]any{"max_targets": totalTargets},
		"target_items": map[string]any{
			"entity":    "devices",
			"query":     "in:devices",
			"total":     totalTargets + 50,
			"truncated": true,
			"items":     items,
		},
	})
	require.NoError(t, err)
	require.Greater(t, len(invocationPayload), pluginMaxPayloadBytes)

	baseConfig := []byte(`{"instance_id":"nom-lab","api_url":"https://na.example.net/nom/api/automation/v1/wrapper"}`)

	compactConfig, store, err := buildActionPluginConfigWithTargetPages(baseConfig, invocationPayload, true)
	require.NoError(t, err)
	require.NotNil(t, store)
	assert.Less(t, len(compactConfig), 4096)

	var decoded struct {
		ActionInvocation struct {
			TargetItems struct {
				Entity    string           `json:"entity"`
				Total     int              `json:"total"`
				Truncated bool             `json:"truncated"`
				Delivery  string           `json:"delivery"`
				ItemCount int              `json:"item_count"`
				Items     []map[string]any `json:"items"`
			} `json:"target_items"`
		} `json:"action_invocation"`
	}
	require.NoError(t, json.Unmarshal(compactConfig, &decoded))
	assert.Equal(t, "devices", decoded.ActionInvocation.TargetItems.Entity)
	assert.Equal(t, totalTargets+50, decoded.ActionInvocation.TargetItems.Total)
	assert.True(t, decoded.ActionInvocation.TargetItems.Truncated)
	assert.Equal(t, pluginTargetDeliveryPaginated, decoded.ActionInvocation.TargetItems.Delivery)
	assert.Equal(t, totalTargets, decoded.ActionInvocation.TargetItems.ItemCount)
	assert.Empty(t, decoded.ActionInvocation.TargetItems.Items)

	assignment := newPluginAssignment(&proto.PluginAssignmentConfig{
		AssignmentId: "assign-action-pages",
		PluginId:     "opentext-nom-inventory",
		Capabilities: []string{"get_config", pluginCapabilityGetTargetPage},
	}, logger.NewTestLogger())

	_, mod := newSizedPluginHTTPHostTestExecution(t, pluginPermissions{}, 16)
	exec := newPluginExecution(nil, assignment)
	exec.mode = pluginExecutionModeAction
	exec.configJSON = compactConfig
	exec.actionTargetPages = store

	cfgLen := exec.hostGetConfig(t.Context(), mod, 0, 8192)
	require.Positive(t, cfgLen)

	seen := 0
	pages := 0
	cursor := ""
	for {
		reqBytes, marshalErr := json.Marshal(pluginTargetPageRequest{
			Cursor:    cursor,
			Limit:     100,
			InputName: actionTargetItemsInputName,
		})
		require.NoError(t, marshalErr)
		n, page := callPluginHostTargetPageWithRespLen(t, exec, mod, reqBytes, 512*1024)
		require.Positive(t, n)
		assert.Equal(t, totalTargets, page.Total)
		seen += len(page.Items)
		pages++
		if !page.HasMore {
			break
		}
		require.NotEmpty(t, page.NextCursor)
		require.NotEqual(t, cursor, page.NextCursor)
		cursor = page.NextCursor
	}
	assert.Equal(t, totalTargets, seen)
	assert.GreaterOrEqual(t, pages, 10)
}

func TestBuildActionPluginConfigWithTargetPagesEdgeCases(t *testing.T) {
	t.Parallel()

	baseConfig := []byte(`{"instance_id":"nom-lab"}`)

	t.Run("legacy assignment without capability keeps inline items", func(t *testing.T) {
		invocation := json.RawMessage(`{"action_id":"opentext-nom.config.sync","target_items":{"entity":"devices","total":1,"items":[{"uid":"sr:1"}]}}`)
		cfg, store, err := buildActionPluginConfigWithTargetPages(baseConfig, invocation, false)
		require.NoError(t, err)
		assert.Nil(t, store)
		assert.Contains(t, string(cfg), `"uid":"sr:1"`)
	})

	t.Run("paginated descriptor with missing items fails closed", func(t *testing.T) {
		invocation := json.RawMessage(`{"action_id":"opentext-nom.config.sync","target_items":{"entity":"devices","delivery":"paginated","item_count":5,"items":[]}}`)
		_, _, err := buildActionPluginConfigWithTargetPages(baseConfig, invocation, true)
		require.ErrorIs(t, err, errPluginTargetPagesUnavailable)
	})

	t.Run("empty items externalizes cleanly with zero item_count", func(t *testing.T) {
		invocation := json.RawMessage(`{"action_id":"opentext-nom.config.sync","target_items":{"entity":"devices","total":0,"items":[]}}`)
		cfg, store, err := buildActionPluginConfigWithTargetPages(baseConfig, invocation, true)
		require.NoError(t, err)
		require.NotNil(t, store)
		assert.Contains(t, string(cfg), `"delivery":"paginated"`)
		assert.Contains(t, string(cfg), `"item_count":0`)
	})
}
