package sdk

import (
	"encoding/json"
	"errors"
	"fmt"
	"strconv"
	"testing"
)

func TestTargetsEachPageIteratesHostPages(t *testing.T) {
	t.Parallel()

	const total = 250
	all := make([]map[string]any, 0, total)
	for i := range total {
		all = append(all, map[string]any{
			"uid": fmt.Sprintf("sr:device:cam-%04d", i+1),
			"ip":  fmt.Sprintf("192.0.2.%d", (i%250)+1),
		})
	}

	client := NewTargetPageClient(func(req TargetPageRequest) (TargetPage, error) {
		offset := 0
		if req.Cursor != "" {
			parsed, err := strconv.Atoi(req.Cursor)
			if err != nil {
				return TargetPage{}, err
			}
			offset = parsed
		}
		end := offset + req.Limit
		if end > len(all) {
			end = len(all)
		}
		hasMore := end < len(all)
		nextCursor := ""
		if hasMore {
			nextCursor = strconv.Itoa(end)
		}
		return TargetPage{
			Cursor:     strconv.Itoa(offset),
			Limit:      req.Limit,
			Items:      all[offset:end],
			NextCursor: nextCursor,
			Total:      len(all),
			HasMore:    hasMore,
		}, nil
	})

	var seen int
	var pages int
	err := client.EachPage(TargetPageOptions{Limit: 100}, func(page TargetPage) error {
		pages++
		seen += len(page.Items)
		return nil
	})
	if err != nil {
		t.Fatalf("EachPage returned error: %v", err)
	}
	if pages != 3 || seen != total {
		t.Fatalf("got pages=%d seen=%d, want pages=3 seen=%d", pages, seen, total)
	}
}

func TestTargetsEachPageFallsBackToInlinePluginInputs(t *testing.T) {
	t.Parallel()

	inlineJSON, err := json.Marshal(map[string]any{
		"schema": "serviceradar.plugin_inputs.v1",
		"inputs": []map[string]any{
			{
				"name": "targets",
				"items": []map[string]any{
					{"uid": "sr:device:1", "ip": "192.0.2.1"},
					{"uid": "sr:device:2", "ip": "192.0.2.2"},
					{"uid": "sr:device:3", "ip": "192.0.2.3"},
				},
			},
			{
				"name": "other",
				"items": []map[string]any{
					{"uid": "sr:device:9", "ip": "198.51.100.9"},
				},
			},
		},
	})
	if err != nil {
		t.Fatalf("marshal inline config: %v", err)
	}

	client := NewTargetPageClient(func(TargetPageRequest) (TargetPage, error) {
		return TargetPage{}, ErrTargetPageUnsupported
	})

	var got []string
	var pages int
	err = client.EachPage(TargetPageOptions{
		Limit:              2,
		InputName:          "targets",
		FallbackConfigJSON: inlineJSON,
	}, func(page TargetPage) error {
		pages++
		for _, item := range page.Items {
			got = append(got, item["uid"].(string))
		}
		return nil
	})
	if err != nil {
		t.Fatalf("EachPage fallback returned error: %v", err)
	}
	if pages != 2 {
		t.Fatalf("got %d pages, want 2", pages)
	}
	if len(got) != 3 || got[0] != "sr:device:1" || got[2] != "sr:device:3" {
		t.Fatalf("unexpected fallback items: %v", got)
	}
}

func TestTargetsEachPageRejectsStalledCursor(t *testing.T) {
	t.Parallel()

	client := NewTargetPageClient(func(req TargetPageRequest) (TargetPage, error) {
		return TargetPage{
			Cursor:     req.Cursor,
			Limit:      10,
			Items:      []map[string]any{{"uid": "sr:device:1"}},
			NextCursor: req.Cursor,
			Total:      100,
			HasMore:    true,
		}, nil
	})

	err := client.EachPage(TargetPageOptions{Limit: 10}, func(TargetPage) error {
		return nil
	})
	if !errors.Is(err, ErrTargetPageInvalidCursor) {
		t.Fatalf("got err=%v, want ErrTargetPageInvalidCursor", err)
	}
}

func TestTargetsEachPageInlineFallbackRequiresPluginInputsV1Schema(t *testing.T) {
	t.Parallel()

	unrelatedJSON, err := json.Marshal(map[string]any{
		"schema": "custom.other.v1",
		"inputs": []map[string]any{
			{
				"name":  "targets",
				"items": []map[string]any{{"uid": "sr:device:1", "ip": "192.0.2.1"}},
			},
		},
	})
	if err != nil {
		t.Fatalf("marshal unrelated config: %v", err)
	}

	client := NewTargetPageClient(func(TargetPageRequest) (TargetPage, error) {
		return TargetPage{}, ErrTargetPageUnsupported
	})

	var got int
	err = client.EachPage(TargetPageOptions{
		Limit:              10,
		FallbackConfigJSON: unrelatedJSON,
	}, func(page TargetPage) error {
		got += len(page.Items)
		return nil
	})
	if err != nil {
		t.Fatalf("EachPage returned error: %v", err)
	}
	if got != 0 {
		t.Fatalf("got %d items from unrelated schema, want 0", got)
	}
}

func TestTargetsEachPageInlineFallbackRejectsHostOnlyTargets(t *testing.T) {
	t.Parallel()

	compactJSON, err := json.Marshal(map[string]any{
		"schema": "serviceradar.plugin_inputs.v1",
		"inputs": []map[string]any{
			{
				"name":       "targets",
				"delivery":   "paginated",
				"item_count": 2400,
				"items":      []map[string]any{},
			},
		},
	})
	if err != nil {
		t.Fatalf("marshal compact config: %v", err)
	}

	for name, client := range map[string]TargetPageClient{
		"no fetcher": Targets,
		"unsupported host": NewTargetPageClient(func(TargetPageRequest) (TargetPage, error) {
			return TargetPage{}, ErrTargetPageUnsupported
		}),
	} {
		calls := 0
		err := client.EachPage(TargetPageOptions{FallbackConfigJSON: compactJSON}, func(TargetPage) error {
			calls++
			return nil
		})
		if !errors.Is(err, ErrTargetPagesUnavailable) {
			t.Fatalf("%s: EachPage error = %v, want ErrTargetPagesUnavailable", name, err)
		}
		if calls != 0 {
			t.Fatalf("%s: callback ran %d times for unavailable targets", name, calls)
		}
	}
}
