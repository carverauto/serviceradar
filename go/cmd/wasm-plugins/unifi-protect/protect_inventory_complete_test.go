package main

import (
	"encoding/json"
	"net/http"
	"testing"
)

// The host marks a camera missing only when a report says its camera list is
// the controller's whole inventory, so neither a failed snapshot nor one with a
// camera it could not identify may say so.
func TestProtectInventoryCompleteOnlyWhenSnapshotSucceeds(t *testing.T) {
	cases := []struct {
		name         string
		path         string
		bootstrap    *fakeProtectRoute
		wantComplete bool
		wantError    bool
	}{
		{name: "integration snapshot", path: "integration", wantComplete: true},
		{name: "bootstrap snapshot", path: "bootstrap", wantComplete: true},
		{
			name: "bootstrap camera without an identity",
			path: "bootstrap",
			bootstrap: &fakeProtectRoute{
				status: http.StatusOK,
				body: `{"cameras":[` +
					`{"id":"` + fakeBootstrapCamID + `","mac":"` + fakeBootstrapCamMAC + `","name":"Dock","state":"CONNECTED","isConnected":true},` +
					`{"name":"Unnamed","state":"CONNECTED","isConnected":true}` +
					`],"lastUpdateId":"invented-update-id"}`,
			},
		},
		{
			name:      "bootstrap refused",
			path:      "bootstrap",
			bootstrap: &fakeProtectRoute{status: http.StatusInternalServerError, body: `{"error":"invented"}`},
			wantError: true,
		},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			config, controller := protectInventoryFixture(tc.path)
			if tc.bootstrap != nil {
				controller.routes["GET "+fakeBootstrapPath] = *tc.bootstrap
			}

			var result struct {
				Details string `json:"details"`
			}
			if err := json.Unmarshal(runProtectCheck(t, config, controller).ResultJSON, &result); err != nil {
				t.Fatalf("decode result: %v", err)
			}
			var details ResultDetails
			if err := json.Unmarshal([]byte(result.Details), &details); err != nil {
				t.Fatalf("decode details: %v", err)
			}

			if details.InventoryComplete != tc.wantComplete {
				t.Fatalf("inventory_complete = %v, want %v (collection_error %q)",
					details.InventoryComplete, tc.wantComplete, details.CollectionError)
			}
			if tc.wantError && details.CollectionError == "" {
				t.Fatal("a refused snapshot reported no collection error")
			}
		})
	}
}
