package main

import (
	"encoding/json"
	"strings"
)

const (
	targetDeliveryPaginated         = "paginated"
	targetPageInputName             = "targets"
	defaultTargetPageLimit          = 100
	targetPageInitialBufBytes       = 256 * 1024
	targetPageMaxBufBytes           = 2 * 1024 * 1024
	targetPageErrTooLarge     int32 = -3
	targetPageErrNotFound     int32 = -4
)

type targetItemsPayload struct {
	Entity    string           `json:"entity"`
	Total     int              `json:"total"`
	Truncated bool             `json:"truncated"`
	Delivery  string           `json:"delivery,omitempty"`
	ItemCount *int             `json:"item_count,omitempty"`
	Items     []map[string]any `json:"items"`
}

func (p targetItemsPayload) deliveredCount() int {
	if p.Delivery == targetDeliveryPaginated && p.ItemCount != nil {
		return *p.ItemCount
	}
	return len(p.Items)
}

type targetPageRequest struct {
	Cursor    string `json:"cursor,omitempty"`
	Limit     int    `json:"limit,omitempty"`
	InputName string `json:"input_name,omitempty"`
}

type targetPageResponse struct {
	Cursor     string           `json:"cursor"`
	Limit      int              `json:"limit"`
	Items      []map[string]any `json:"items"`
	NextCursor string           `json:"next_cursor"`
	Total      int              `json:"total"`
	HasMore    bool             `json:"has_more"`
}

func parseTargetItems(raw map[string]json.RawMessage) (targetItemsPayload, error) {
	var invocation struct {
		TargetItems *targetItemsPayload `json:"target_items"`
	}
	if json.Unmarshal(raw["action_invocation"], &invocation) != nil || invocation.TargetItems == nil {
		return targetItemsPayload{}, runError("opentext_nom_check_targets_missing")
	}
	targets := *invocation.TargetItems
	if entity := strings.TrimSpace(targets.Entity); entity != "" && entity != "devices" {
		return targetItemsPayload{}, runError("opentext_nom_check_targets_invalid")
	}
	switch targets.Delivery {
	case "":
		if targets.ItemCount != nil && *targets.ItemCount != len(targets.Items) {
			return targetItemsPayload{}, runError("opentext_nom_check_targets_invalid")
		}
	case targetDeliveryPaginated:
		if targets.ItemCount == nil || *targets.ItemCount < 0 {
			return targetItemsPayload{}, runError("opentext_nom_check_targets_invalid")
		}
		if len(targets.Items) > 0 && len(targets.Items) != *targets.ItemCount {
			return targetItemsPayload{}, runError("opentext_nom_check_targets_invalid")
		}
	default:
		return targetItemsPayload{}, runError("opentext_nom_check_targets_invalid")
	}
	return targets, nil
}

func forEachTargetPage(
	targets targetItemsPayload,
	limit int,
	fn func(items []map[string]any) (stop bool, err error),
) error {
	if fn == nil {
		return nil
	}
	if limit <= 0 {
		limit = defaultTargetPageLimit
	}
	if targets.Delivery != targetDeliveryPaginated {
		for offset := 0; offset < len(targets.Items); offset += limit {
			end := offset + limit
			if end > len(targets.Items) {
				end = len(targets.Items)
			}
			stop, err := fn(targets.Items[offset:end])
			if err != nil || stop {
				return err
			}
		}
		return nil
	}

	expected := targets.deliveredCount()
	if expected == 0 {
		return nil
	}

	buf := make([]byte, targetPageInitialBufBytes)
	cursor := ""
	seen := 0
	for {
		page, nextBuf, err := fetchTargetPage(cursor, limit, targetPageInputName, buf)
		buf = nextBuf
		if err != nil {
			return err
		}
		seen += len(page.Items)
		if seen > expected {
			return runError("opentext_nom_targets_page_failed")
		}
		if len(page.Items) > 0 {
			stop, err := fn(page.Items)
			if err != nil || stop {
				return err
			}
		}
		if !page.HasMore {
			if seen != expected {
				return runError("opentext_nom_targets_page_failed")
			}
			return nil
		}
		if page.NextCursor == "" || page.NextCursor == cursor {
			return runError("opentext_nom_targets_page_failed")
		}
		cursor = page.NextCursor
	}
}

func fetchTargetPage(cursor string, limit int, inputName string, buf []byte) (targetPageResponse, []byte, error) {
	if len(buf) < targetPageInitialBufBytes {
		buf = make([]byte, targetPageInitialBufBytes)
	}
	reqBytes, err := json.Marshal(targetPageRequest{
		Cursor:    cursor,
		Limit:     limit,
		InputName: inputName,
	})
	if err != nil {
		return targetPageResponse{}, buf, runError("opentext_nom_targets_page_failed")
	}

	for {
		n := callHostGetTargetPage(reqBytes, buf)
		if n == targetPageErrTooLarge && len(buf) < targetPageMaxBufBytes {
			nextSize := len(buf) * 2
			if nextSize > targetPageMaxBufBytes {
				nextSize = targetPageMaxBufBytes
			}
			buf = make([]byte, nextSize)
			continue
		}
		if n < 0 || int(n) > len(buf) {
			return targetPageResponse{}, buf, runError("opentext_nom_targets_page_failed")
		}
		var page targetPageResponse
		if err := json.Unmarshal(buf[:n], &page); err != nil {
			return targetPageResponse{}, buf, runError("opentext_nom_targets_page_failed")
		}
		return page, buf, nil
	}
}

func collectTargetItems(targets targetItemsPayload) ([]map[string]any, error) {
	if targets.Delivery != targetDeliveryPaginated {
		return targets.Items, nil
	}
	items := make([]map[string]any, 0, targets.deliveredCount())
	err := forEachTargetPage(targets, defaultTargetPageLimit, func(page []map[string]any) (bool, error) {
		items = append(items, page...)
		return false, nil
	})
	if err != nil {
		return nil, err
	}
	return items, nil
}
