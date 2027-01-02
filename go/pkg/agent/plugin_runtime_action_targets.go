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
	"encoding/json"
	"strconv"
)

const actionTargetItemsInputName = "targets"

func buildActionPluginConfigWithTargetPages(
	baseConfig []byte,
	invocationPayload json.RawMessage,
	supportsTargetPages bool,
) ([]byte, *pluginTargetPageStore, error) {
	if _, isNotification := decodeNotificationDelivery(invocationPayload); isNotification {
		cfg, err := buildNotificationPluginConfig(baseConfig, invocationPayload)
		return cfg, nil, err
	}
	if !supportsTargetPages || len(bytes.TrimSpace(invocationPayload)) == 0 {
		cfg, err := buildActionPluginConfig(baseConfig, invocationPayload)
		return cfg, nil, err
	}

	var actionMap map[string]json.RawMessage
	if err := json.Unmarshal(invocationPayload, &actionMap); err != nil {
		cfg, buildErr := buildActionPluginConfig(baseConfig, invocationPayload)
		return cfg, nil, buildErr
	}

	rawTargetItems, hasTargetItems := actionMap["target_items"]
	trimmedTargetItems := bytes.TrimSpace(rawTargetItems)
	if !hasTargetItems || len(trimmedTargetItems) == 0 || bytes.Equal(trimmedTargetItems, []byte("null")) {
		cfg, err := buildActionPluginConfig(baseConfig, invocationPayload)
		return cfg, nil, err
	}
	if len(rawTargetItems) > pluginMaxTargetPagesBytes {
		return nil, nil, errPluginTargetPagesMalformed
	}

	var targetItemsMap map[string]json.RawMessage
	if err := json.Unmarshal(rawTargetItems, &targetItemsMap); err != nil {
		return nil, nil, errPluginTargetPagesMalformed
	}

	rawItems, hasItems := targetItemsMap["items"]
	trimmedItems := bytes.TrimSpace(rawItems)
	if !hasItems || len(trimmedItems) == 0 || bytes.Equal(trimmedItems, []byte("null")) {
		cfg, err := buildActionPluginConfig(baseConfig, invocationPayload)
		return cfg, nil, err
	}

	var items []json.RawMessage
	if err := json.Unmarshal(rawItems, &items); err != nil {
		return nil, nil, errPluginTargetPagesMalformed
	}

	var meta struct {
		Entity    string `json:"entity"`
		Query     string `json:"query"`
		Delivery  string `json:"delivery"`
		ItemCount *int   `json:"item_count"`
	}
	if err := json.Unmarshal(rawTargetItems, &meta); err != nil {
		return nil, nil, errPluginTargetPagesMalformed
	}
	if meta.Delivery == pluginTargetDeliveryPaginated && len(items) == 0 {
		if meta.ItemCount == nil {
			return nil, nil, errPluginTargetPagesMalformed
		}
		if *meta.ItemCount > 0 {
			return nil, nil, errPluginTargetPagesUnavailable
		}
	}

	store, err := buildPluginTargetPageStore([]pluginTargetInputBlock{{
		Name:     actionTargetItemsInputName,
		Entity:   meta.Entity,
		Query:    meta.Query,
		Delivery: pluginTargetDeliveryPaginated,
		Items:    items,
	}})
	if err != nil {
		return nil, nil, err
	}

	targetItemsMap["items"] = json.RawMessage("[]")
	targetItemsMap["delivery"] = json.RawMessage(`"` + pluginTargetDeliveryPaginated + `"`)
	targetItemsMap["item_count"] = json.RawMessage(strconv.Itoa(len(items)))

	compactTargetItems, err := json.Marshal(targetItemsMap)
	if err != nil {
		return nil, nil, err
	}
	actionMap["target_items"] = compactTargetItems

	compactInvocation, err := json.Marshal(actionMap)
	if err != nil {
		return nil, nil, err
	}
	configJSON, err := buildActionPluginConfig(baseConfig, compactInvocation)
	if err != nil {
		return nil, nil, err
	}
	return configJSON, store, nil
}
