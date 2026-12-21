package sdk

import (
	"encoding/json"
	"errors"
	"strconv"
	"strings"
)

const (
	pluginInputsSchemaV1    = "serviceradar.plugin_inputs.v1"
	targetDeliveryPaginated = "paginated"
	defaultTargetPageLimit  = 100
	maxTargetPageLimit      = 500
)

// ErrTargetPageUnsupported signals that the host runtime does not expose or
// grant get_target_page, allowing Targets.EachPage to fall back transparently
// to inline serviceradar.plugin_inputs.v1 items.
var ErrTargetPageUnsupported = errors.New("get_target_page unsupported by host")

// ErrTargetPagesUnavailable signals that the inline fallback config describes
// targets that live only in the host's paginated store (delivery "paginated"
// without the advertised inline items), so the fallback cannot serve them.
var ErrTargetPagesUnavailable = errors.New("paginated targets are unavailable without get_target_page")

// ErrTargetPageInvalidCursor signals a non-advancing cursor from a page fetcher.
var ErrTargetPageInvalidCursor = errors.New("target page cursor did not advance")

// TargetPageRequest is the JSON request envelope sent to env.get_target_page.
type TargetPageRequest struct {
	Cursor    string `json:"cursor,omitempty"`
	Limit     int    `json:"limit,omitempty"`
	InputName string `json:"input_name,omitempty"`
}

// TargetPage is one page of targets returned by env.get_target_page or
// synthesized from inline serviceradar.plugin_inputs.v1 items.
type TargetPage struct {
	Cursor     string           `json:"cursor"`
	Limit      int              `json:"limit"`
	Items      []map[string]any `json:"items"`
	NextCursor string           `json:"next_cursor"`
	Total      int              `json:"total"`
	HasMore    bool             `json:"has_more"`
}

// TargetPageOptions configures Targets.EachPage iteration.
type TargetPageOptions struct {
	Limit              int
	InputName          string
	FallbackConfigJSON []byte
}

// TargetPageFetcher fetches one page from the host ABI (or a test double).
type TargetPageFetcher func(TargetPageRequest) (TargetPage, error)

// TargetPageClient iterates paginated policy targets with transparent fallback
// to inline serviceradar.plugin_inputs.v1 payloads.
type TargetPageClient struct {
	fetch TargetPageFetcher
}

// Targets reads inline inputs by default. Use NewTargetPageClient for host calls.
//
//nolint:gochecknoglobals // The SDK exposes Targets.EachPage alongside Log without requiring client setup.
var Targets TargetPageClient

// NewTargetPageClient constructs a client backed by a custom host fetcher.
func NewTargetPageClient(fetch TargetPageFetcher) TargetPageClient {
	return TargetPageClient{fetch: fetch}
}

// EachPage iterates all target pages until exhausted or fn returns an error.
// When the host does not support get_target_page (nil fetcher or
// ErrTargetPageUnsupported on the first request), EachPage falls back to paging
// inline serviceradar.plugin_inputs.v1 items from opts.FallbackConfigJSON.
func (c TargetPageClient) EachPage(opts TargetPageOptions, fn func(TargetPage) error) error {
	if fn == nil {
		return nil
	}

	limit := clampTargetPageLimit(opts.Limit)
	if c.fetch == nil {
		return eachInlineTargetPage(opts.FallbackConfigJSON, opts.InputName, limit, fn)
	}

	cursor := ""
	for {
		page, err := c.fetch(TargetPageRequest{
			Cursor:    cursor,
			Limit:     limit,
			InputName: opts.InputName,
		})
		if err != nil {
			if cursor == "" && errors.Is(err, ErrTargetPageUnsupported) {
				return eachInlineTargetPage(opts.FallbackConfigJSON, opts.InputName, limit, fn)
			}
			return err
		}

		if err := fn(page); err != nil {
			return err
		}
		if !page.HasMore {
			return nil
		}
		if page.NextCursor == "" || page.NextCursor == cursor {
			return ErrTargetPageInvalidCursor
		}
		cursor = page.NextCursor
	}
}

func clampTargetPageLimit(limit int) int {
	if limit <= 0 {
		return defaultTargetPageLimit
	}
	if limit > maxTargetPageLimit {
		return maxTargetPageLimit
	}
	return limit
}

type inlinePluginInputsEnvelope struct {
	Schema string `json:"schema"`
	Inputs []struct {
		Name      string           `json:"name"`
		Delivery  string           `json:"delivery"`
		ItemCount *int             `json:"item_count"`
		Items     []map[string]any `json:"items"`
	} `json:"inputs"`
}

func eachInlineTargetPage(
	configJSON []byte,
	inputName string,
	limit int,
	fn func(TargetPage) error,
) error {
	items, err := extractInlineTargetItems(configJSON, inputName)
	if err != nil {
		return err
	}

	total := len(items)
	if total == 0 {
		return fn(TargetPage{
			Cursor:     "0",
			Limit:      limit,
			Items:      []map[string]any{},
			NextCursor: "",
			Total:      0,
			HasMore:    false,
		})
	}

	for offset := 0; offset < total; offset += limit {
		end := offset + limit
		if end > total {
			end = total
		}
		hasMore := end < total
		nextCursor := ""
		if hasMore {
			nextCursor = strconv.Itoa(end)
		}
		page := TargetPage{
			Cursor:     strconv.Itoa(offset),
			Limit:      limit,
			Items:      items[offset:end],
			NextCursor: nextCursor,
			Total:      total,
			HasMore:    hasMore,
		}
		if err := fn(page); err != nil {
			return err
		}
	}

	return nil
}

func extractInlineTargetItems(configJSON []byte, inputName string) ([]map[string]any, error) {
	if len(strings.TrimSpace(string(configJSON))) == 0 {
		return nil, nil
	}

	var env inlinePluginInputsEnvelope
	if err := json.Unmarshal(configJSON, &env); err != nil {
		return nil, err
	}
	if env.Schema != pluginInputsSchemaV1 {
		return nil, nil
	}

	filterName := strings.TrimSpace(inputName)
	var out []map[string]any
	for _, in := range env.Inputs {
		if filterName != "" && strings.TrimSpace(in.Name) != filterName {
			continue
		}
		if in.ItemCount != nil && len(in.Items) > 0 && *in.ItemCount != len(in.Items) {
			return nil, ErrTargetPagesUnavailable
		}
		if in.Delivery == targetDeliveryPaginated && len(in.Items) == 0 &&
			(in.ItemCount == nil || *in.ItemCount != 0) {
			return nil, ErrTargetPagesUnavailable
		}
		out = append(out, in.Items...)
	}
	return out, nil
}
