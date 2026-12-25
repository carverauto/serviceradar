package main

import (
	"encoding/json"
	"os"
	"testing"
)

func TestAxisEventStateReadsTheSharedCases(t *testing.T) {
	raw, err := os.ReadFile("testdata/axis_event_states.json")
	if err != nil {
		t.Fatal(err)
	}
	var shared struct {
		Cases []struct {
			Data  map[string]any `json:"data"`
			State string         `json:"state"`
		} `json:"cases"`
	}
	if err := json.Unmarshal(raw, &shared); err != nil {
		t.Fatal(err)
	}
	if len(shared.Cases) == 0 {
		t.Fatal("no shared cases")
	}
	for _, tc := range shared.Cases {
		active, known := axisEventState(tc.Data)
		got := ""
		if known {
			got = "cleared"
			if active {
				got = "active"
			}
		}
		if got != tc.State {
			t.Errorf("%v reads as %q, want %q", tc.Data, got, tc.State)
		}
	}
}
