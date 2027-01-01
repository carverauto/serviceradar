package main

import (
	"encoding/json"
	"errors"
	"fmt"
	"strings"
	"testing"

	"github.com/carverauto/serviceradar-sdk-go/v2/sdk"
)

type fakeHTTP struct {
	requests  []sdk.HTTPRequest
	responses map[string]fakeResponse
}

type fakeResponse struct {
	status int
	body   string
	err    error
}

func (f *fakeHTTP) Do(req sdk.HTTPRequest) (*sdk.HTTPResponse, error) {
	f.requests = append(f.requests, req)

	resp, ok := f.responses[req.URL]
	if !ok {
		return &sdk.HTTPResponse{Status: 404, Body: []byte("not found")}, nil
	}
	if resp.err != nil {
		return nil, resp.err
	}

	status := resp.status
	if status == 0 {
		status = 200
	}

	return &sdk.HTTPResponse{Status: status, Body: []byte(resp.body)}, nil
}

func swapHTTP(t *testing.T, fake *fakeHTTP) {
	t.Helper()

	prev := netboxHTTP
	netboxHTTP = fake
	t.Cleanup(func() { netboxHTTP = prev })
}

func testSource() SourceConfig {
	return SourceConfig{
		SourceID: "lab",
		BaseURL:  "https://netbox.example.com",
		APIToken: "secret-token",
	}
}

func deviceJSON(id int, name, ip4 string) string {
	primary := "null"
	if ip4 != "" {
		primary = fmt.Sprintf(`{"id": %d, "address": %q}`, id+1000, ip4)
	}

	return fmt.Sprintf(`{
		"id": %d,
		"name": %q,
		"device_type": {"id": 1, "manufacturer": {"id": 1, "name": "Cisco"}, "model": "C9300"},
		"role": {"id": 2, "name": "access-switch"},
		"site": {"id": 3, "name": "austin-dc"},
		"status": {"value": "active", "label": "Active"},
		"primary_ip4": %s,
		"primary_ip6": null,
		"description": "",
		"created": "2026-01-01T00:00:00Z",
		"last_updated": "2026-06-01T00:00:00Z"
	}`, id, name, primary)
}

func pageJSON(count int, next string, devices ...string) string {
	nextJSON := "null"
	if next != "" {
		nextJSON = fmt.Sprintf("%q", next)
	}

	return fmt.Sprintf(`{"count": %d, "next": %s, "previous": null, "results": [%s]}`,
		count, nextJSON, strings.Join(devices, ","))
}

func TestInventorySyncFetchesAllPages(t *testing.T) {
	fake := &fakeHTTP{responses: map[string]fakeResponse{
		"https://netbox.example.com/api/dcim/devices/?limit=100": {
			body: pageJSON(3, "https://netbox.example.com/api/dcim/devices/?limit=100&offset=2",
				deviceJSON(1, "sw-1", "10.0.0.1/24"), deviceJSON(2, "sw-2", "10.0.0.2/24")),
		},
		"https://netbox.example.com/api/dcim/devices/?limit=100&offset=2": {
			body: pageJSON(3, "", deviceJSON(3, "sw-3", "10.0.0.3/24")),
		},
	}}
	swapHTTP(t, fake)

	result := runInventorySyncSource(testSource())

	if result.Status != sdk.StatusOK {
		t.Fatalf("expected OK result, got %v: %s", result.Status, result.Summary)
	}
	if len(result.DeviceDiscovery) != 1 {
		t.Fatalf("expected one discovery envelope, got %d", len(result.DeviceDiscovery))
	}

	discovery := result.DeviceDiscovery[0]
	if len(discovery.Devices) != 3 {
		t.Fatalf("expected 3 devices across pages, got %d", len(discovery.Devices))
	}
	if discovery.Source != "netbox" {
		t.Fatalf("expected source netbox, got %q", discovery.Source)
	}
	if discovery.Metadata["snapshot_complete"] != true {
		t.Fatalf("expected snapshot_complete=true, got %v", discovery.Metadata["snapshot_complete"])
	}
	if discovery.Metadata["source_instance"] != "lab" {
		t.Fatalf("expected source_instance lab, got %v", discovery.Metadata["source_instance"])
	}
	if discovery.CollectionID == "" || len(discovery.CollectionID) > 160 {
		t.Fatalf("collection id missing or unbounded: %q", discovery.CollectionID)
	}
	if len(discovery.ReferenceHash) != 64 || strings.ContainsAny(discovery.ReferenceHash, ":ghijklmnopqrstuvwxyz") {
		t.Fatalf("reference_hash must be a bare 64-hex digest, got %q", discovery.ReferenceHash)
	}

	wantIDs := []string{"netbox:lab:device:1", "netbox:lab:device:2", "netbox:lab:device:3"}
	for i, want := range wantIDs {
		if discovery.Devices[i].DeviceID != want {
			t.Fatalf("device %d: expected id %q, got %q", i, want, discovery.Devices[i].DeviceID)
		}
	}

	for _, req := range fake.requests {
		if req.Headers["Authorization"] != "Token secret-token" {
			t.Fatalf("expected NetBox token auth header, got %q", req.Headers["Authorization"])
		}
		if req.Headers["Accept"] != "application/json" {
			t.Fatalf("expected JSON accept header, got %q", req.Headers["Accept"])
		}
	}
}

func TestInventorySyncMidPaginationFailureEmitsNothing(t *testing.T) {
	fake := &fakeHTTP{responses: map[string]fakeResponse{
		"https://netbox.example.com/api/dcim/devices/?limit=100": {
			body: pageJSON(3, "https://netbox.example.com/api/dcim/devices/?limit=100&offset=2",
				deviceJSON(1, "sw-1", "10.0.0.1/24"), deviceJSON(2, "sw-2", "10.0.0.2/24")),
		},
		"https://netbox.example.com/api/dcim/devices/?limit=100&offset=2": {
			status: 500,
			body:   "boom",
		},
	}}
	swapHTTP(t, fake)

	result := runInventorySyncSource(testSource())

	if result.Status != sdk.StatusCritical {
		t.Fatalf("expected Critical on mid-pagination failure, got %v", result.Status)
	}
	if len(result.DeviceDiscovery) != 0 {
		t.Fatalf("partial snapshot must not be emitted, got %d envelopes", len(result.DeviceDiscovery))
	}
}

func TestInventorySyncCountChangeAborts(t *testing.T) {
	fake := &fakeHTTP{responses: map[string]fakeResponse{
		"https://netbox.example.com/api/dcim/devices/?limit=100": {
			body: pageJSON(3, "https://netbox.example.com/api/dcim/devices/?limit=100&offset=2",
				deviceJSON(1, "sw-1", "10.0.0.1/24"), deviceJSON(2, "sw-2", "10.0.0.2/24")),
		},
		"https://netbox.example.com/api/dcim/devices/?limit=100&offset=2": {
			body: pageJSON(5, "", deviceJSON(3, "sw-3", "10.0.0.3/24")),
		},
	}}
	swapHTTP(t, fake)

	result := runInventorySyncSource(testSource())

	if result.Status != sdk.StatusCritical {
		t.Fatalf("expected Critical on count drift, got %v", result.Status)
	}
	if len(result.DeviceDiscovery) != 0 {
		t.Fatalf("expected no envelope on count drift, got %d", len(result.DeviceDiscovery))
	}
}

func TestInventorySyncTransportErrorEmitsNothing(t *testing.T) {
	fake := &fakeHTTP{responses: map[string]fakeResponse{
		"https://netbox.example.com/api/dcim/devices/?limit=100": {err: errors.New("dial timeout")},
	}}
	swapHTTP(t, fake)

	result := runInventorySyncSource(testSource())

	if result.Status != sdk.StatusCritical {
		t.Fatalf("expected Critical on transport error, got %v", result.Status)
	}
	if len(result.DeviceDiscovery) != 0 {
		t.Fatalf("expected no envelope on transport error, got %d", len(result.DeviceDiscovery))
	}
	if strings.Contains(result.Summary, "dial timeout") {
		t.Fatalf("transport error detail must not leak into the result: %q", result.Summary)
	}
}

func TestInventorySyncSkipsDevicesWithoutPrimaryIP(t *testing.T) {
	fake := &fakeHTTP{responses: map[string]fakeResponse{
		"https://netbox.example.com/api/dcim/devices/?limit=100": {
			body: pageJSON(2, "",
				deviceJSON(1, "sw-1", "10.0.0.1/24"), deviceJSON(2, "sw-no-ip", "")),
		},
	}}
	swapHTTP(t, fake)

	result := runInventorySyncSource(testSource())

	discovery := result.DeviceDiscovery[0]
	if len(discovery.Devices) != 1 {
		t.Fatalf("expected 1 device, got %d", len(discovery.Devices))
	}
	if discovery.Metadata["snapshot_complete"] != true {
		t.Fatalf("missing primary IP must not mark the snapshot incomplete")
	}
	if discovery.Metadata["devices_without_primary_ip"] != 1 {
		t.Fatalf("expected devices_without_primary_ip=1, got %v",
			discovery.Metadata["devices_without_primary_ip"])
	}
}

func TestInventorySyncMalformedRowMarksIncomplete(t *testing.T) {
	fake := &fakeHTTP{responses: map[string]fakeResponse{
		"https://netbox.example.com/api/dcim/devices/?limit=100": {
			body: pageJSON(2, "",
				deviceJSON(1, "sw-1", "10.0.0.1/24"), `{"name": "row-without-id"}`),
		},
	}}
	swapHTTP(t, fake)

	result := runInventorySyncSource(testSource())

	discovery := result.DeviceDiscovery[0]
	if len(discovery.Devices) != 1 {
		t.Fatalf("expected 1 device, got %d", len(discovery.Devices))
	}
	if discovery.Metadata["snapshot_complete"] != false {
		t.Fatalf("malformed row must mark the snapshot incomplete so absence marking is skipped")
	}
}

func TestInventorySyncAppliesNetworkBlacklist(t *testing.T) {
	fake := &fakeHTTP{responses: map[string]fakeResponse{
		"https://netbox.example.com/api/dcim/devices/?limit=100": {
			body: pageJSON(2, "",
				deviceJSON(1, "keep", "10.0.0.1/24"), deviceJSON(2, "drop", "192.168.50.7/24")),
		},
	}}
	swapHTTP(t, fake)

	src := testSource()
	src.NetworkBlacklist = []string{"192.168.0.0/16"}

	result := runInventorySyncSource(src)

	discovery := result.DeviceDiscovery[0]
	if len(discovery.Devices) != 1 || discovery.Devices[0].Hostname != "keep" {
		t.Fatalf("expected only the non-blacklisted device, got %+v", discovery.Devices)
	}
	if discovery.Metadata["snapshot_complete"] != true {
		t.Fatalf("blacklist filtering must not mark the snapshot incomplete")
	}
}

func TestBuildDiscoveredDeviceMapping(t *testing.T) {
	fake := &fakeHTTP{responses: map[string]fakeResponse{
		"https://netbox.example.com/api/dcim/devices/?limit=100": {
			body: pageJSON(1, "", deviceJSON(42, "core-sw", "10.1.2.3/24")),
		},
	}}
	swapHTTP(t, fake)

	result := runInventorySyncSource(testSource())

	device := result.DeviceDiscovery[0].Devices[0]
	if device.DeviceID != "netbox:lab:device:42" {
		t.Fatalf("unexpected device id %q", device.DeviceID)
	}
	if device.IP != "10.1.2.3" {
		t.Fatalf("expected CIDR-stripped IP, got %q", device.IP)
	}
	if device.Hostname != "core-sw" || device.VendorName != "Cisco" || device.Model != "C9300" {
		t.Fatalf("unexpected identity mapping: %+v", device)
	}
	if device.Role != "access-switch" || device.Status != "active" {
		t.Fatalf("unexpected role/status mapping: %+v", device)
	}
	if device.Location == nil || device.Location.SiteName != "austin-dc" {
		t.Fatalf("expected site location, got %+v", device.Location)
	}
	if device.Metadata["netbox_device_id"] != "lab:42" {
		t.Fatalf("netbox_device_id must be source-scoped to prevent cross-instance merges, got %+v", device.Metadata)
	}
	if device.Metadata["integration_id"] != "netbox:lab:device:42" {
		t.Fatalf("integration_id must carry the netbox: source prefix, got %+v", device.Metadata)
	}
	if device.Metadata["integration_type"] != "netbox" {
		t.Fatalf("expected integration_type netbox, got %+v", device.Metadata)
	}
	if device.Metadata["role"] != "access-switch" || device.Metadata["site"] != "austin-dc" {
		t.Fatalf("expected role/site metadata for UI provenance, got %+v", device.Metadata)
	}
	if device.Labels["provider"] != "netbox" || device.Labels["source_id"] != "lab" {
		t.Fatalf("unexpected labels: %+v", device.Labels)
	}
}

func TestPrimaryIPTakesIPv4OnlyWhenUsable(t *testing.T) {
	cases := []struct {
		name, ip4, ip6, want string
	}{
		{"v6-only", `null`, `{"id": 1, "address": "2001:db8::7/64"}`, "2001:db8::7"},
		{"dual-stack", `{"id": 2, "address": "192.0.2.7/24"}`, `{"id": 3, "address": "2001:db8::7/64"}`, "192.0.2.7"},
		// A 169.254/16 IPv4 is link-local: the routable IPv6 wins.
		{"apipa-v4", `{"id": 4, "address": "169.254.1.5/16"}`, `{"id": 5, "address": "2001:db8::5/64"}`, "2001:db8::5"},
		// A link-local-only device keeps its link-local rather than being dropped.
		{"link-local-only", `{"id": 6, "address": "169.254.1.6/16"}`, `null`, "169.254.1.6"},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			row := fmt.Sprintf(`{
				"id": 7,
				"name": %q,
				"primary_ip4": %s,
				"primary_ip6": %s,
				"role": {"name": "server"},
				"site": {"name": "lab"},
				"status": {"value": "active"},
				"device_type": {"manufacturer": {"name": "Dell"}, "model": "R650"}
			}`, tc.name, tc.ip4, tc.ip6)
			fake := &fakeHTTP{responses: map[string]fakeResponse{
				"https://netbox.example.com/api/dcim/devices/?limit=100": {body: pageJSON(1, "", row)},
			}}
			swapHTTP(t, fake)

			result := runInventorySyncSource(testSource())

			device := result.DeviceDiscovery[0].Devices[0]
			if device.IP != tc.want {
				t.Fatalf("primary IP = %q, want %q", device.IP, tc.want)
			}
		})
	}
}

func TestInventorySyncHonorsPageSizeAndInsecure(t *testing.T) {
	fake := &fakeHTTP{responses: map[string]fakeResponse{
		"https://netbox.example.net/api/dcim/devices/?limit=25": {
			body: pageJSON(1, "", deviceJSON(1, "sw-1.example.net", "192.0.2.1/24")),
		},
	}}
	swapHTTP(t, fake)

	src := testSource()
	src.BaseURL = "https://netbox.example.net"
	src.PageSize = 25
	src.InsecureSkipVerify = true

	result := runInventorySyncSource(src)

	if result.Status != sdk.StatusOK {
		t.Fatalf("expected OK, got %v: %s", result.Status, result.Summary)
	}
	if len(fake.requests) != 2 {
		t.Fatalf("expected device + cached site request, got %d", len(fake.requests))
	}
	if fake.requests[1].URL != "https://netbox.example.net/api/dcim/sites/?limit=25" {
		t.Fatalf("expected site lookup to honor page_size, got %q", fake.requests[1].URL)
	}
	for i, req := range fake.requests {
		if !req.InsecureSkipVerify {
			t.Fatalf("request %d: expected insecure_skip_verify to pass through to the host request", i)
		}
	}
}

func TestRunInventorySyncMultiSourcePartialFailureStaysOK(t *testing.T) {
	fake := &fakeHTTP{responses: map[string]fakeResponse{
		"https://good.example.com/api/dcim/devices/?limit=100": {
			body: pageJSON(1, "", deviceJSON(1, "sw-1", "10.0.0.1/24")),
		},
		"https://bad.example.com/api/dcim/devices/?limit=100": {status: 500, body: "boom"},
	}}
	swapHTTP(t, fake)

	cfg := Config{Sources: []SourceConfig{
		{SourceID: "good", BaseURL: "https://good.example.com", APIToken: "t"},
		{SourceID: "bad", BaseURL: "https://bad.example.com", APIToken: "t"},
	}}

	result := runInventorySync(cfg)

	if result.Status != sdk.StatusOK {
		t.Fatalf("partial failure must stay OK so healthy sources ingest, got %v", result.Status)
	}
	if len(result.DeviceDiscovery) != 1 {
		t.Fatalf("expected one healthy envelope, got %d", len(result.DeviceDiscovery))
	}
	if result.Labels["sources_failed"] != "1" {
		t.Fatalf("expected sources_failed=1 label, got %+v", result.Labels)
	}
}

func TestRunInventorySyncAllSourcesFailedIsCritical(t *testing.T) {
	fake := &fakeHTTP{responses: map[string]fakeResponse{}}
	swapHTTP(t, fake)

	cfg := Config{Sources: []SourceConfig{
		{SourceID: "a", BaseURL: "https://a.example.com", APIToken: "t"},
		{SourceID: "b", BaseURL: "https://b.example.com", APIToken: "t"},
	}}

	result := runInventorySync(cfg)

	if result.Status != sdk.StatusCritical {
		t.Fatalf("expected Critical when every source fails, got %v", result.Status)
	}
}

func TestRunInventorySyncFlatSingleSourceConfig(t *testing.T) {
	fake := &fakeHTTP{responses: map[string]fakeResponse{
		"https://netbox.example.com/api/dcim/devices/?limit=100": {
			body: pageJSON(1, "", deviceJSON(1, "sw-1", "10.0.0.1/24")),
		},
	}}
	swapHTTP(t, fake)

	cfg := Config{SourceID: "lab", BaseURL: "https://netbox.example.com", APIToken: "secret-token"}

	result := runInventorySync(cfg)

	if result.Status != sdk.StatusOK {
		t.Fatalf("expected OK for flat config, got %v: %s", result.Status, result.Summary)
	}
	if len(result.DeviceDiscovery) != 1 {
		t.Fatalf("expected one envelope, got %d", len(result.DeviceDiscovery))
	}
}

func TestRunInventorySyncMissingConfigNamesTheMissingPiece(t *testing.T) {
	cases := []struct {
		name    string
		cfg     Config
		summary string
	}{
		{
			name:    "nothing configured",
			cfg:     Config{},
			summary: "has no source configured",
		},
		{
			name:    "token without base_url",
			cfg:     Config{SourceID: "lab", APIToken: "secret-token"},
			summary: "NetBox source lab has no base_url configured",
		},
		{
			name:    "base_url without token",
			cfg:     Config{SourceID: "lab", BaseURL: "https://netbox.example.com"},
			summary: "NetBox source lab has no api_token configured",
		},
		{
			name:    "base_url without a scheme",
			cfg:     Config{SourceID: "lab", BaseURL: "netbox.example.com", APIToken: "t"},
			summary: "NetBox source lab has an invalid base_url: base url must be http or https",
		},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			result := runInventorySync(tc.cfg)

			if result.Status != sdk.StatusUnknown {
				t.Fatalf("expected Unknown, got %v", result.Status)
			}
			if !strings.Contains(result.Summary, tc.summary) {
				t.Fatalf("summary must name the missing piece %q, got %q", tc.summary, result.Summary)
			}
		})
	}
}

func TestRunInventorySyncMissingBaseURLInSourcesEntry(t *testing.T) {
	cfg := Config{Sources: []SourceConfig{{SourceID: "lab", APIToken: "secret-token"}}}

	result := runInventorySync(cfg)

	if result.Status != sdk.StatusUnknown {
		t.Fatalf("expected Unknown, got %v", result.Status)
	}
	if !strings.Contains(result.Summary, "NetBox source lab has no base_url configured") {
		t.Fatalf("summary must name base_url, got %q", result.Summary)
	}
}

func TestRelativizePath(t *testing.T) {
	cases := map[string]string{
		"":                             "",
		"/api/dcim/devices/?offset=50": "/api/dcim/devices/?offset=50",
		"https://netbox.example.com/api/dcim/devices/?offset=50":  "/api/dcim/devices/?offset=50",
		"http://netbox.example.com:8000/api/dcim/devices/?page=2": "/api/dcim/devices/?page=2",
		"https://netbox.example.com":                              "",
		"//evil.example.com/path":                                 "",
		"ftp://x/path":                                            "",
	}

	for input, want := range cases {
		if got := relativizePath(input); got != want {
			t.Fatalf("relativizePath(%q) = %q, want %q", input, got, want)
		}
	}
}

func TestNormalizeSourceInstance(t *testing.T) {
	cases := map[string]string{
		"lab":           "lab",
		"Lab 01":        "lab-01",
		"":              "netbox.example.com",
		"--weird--":     "weird",
		"UPPER_case.ok": "upper_case.ok",
		"@@@":           "netbox",
	}

	for input, want := range cases {
		if got := normalizeSourceInstance(input, "https://netbox.example.com"); got != want {
			t.Fatalf("normalizeSourceInstance(%q) = %q, want %q", input, got, want)
		}
	}
}

func TestSnapshotHashIsOrderStableBareHex(t *testing.T) {
	a := sdk.DiscoveredDevice{DeviceID: "netbox:lab:device:1"}
	b := sdk.DiscoveredDevice{DeviceID: "netbox:lab:device:2"}

	one := snapshotHash("lab", []sdk.DiscoveredDevice{a, b})
	two := snapshotHash("lab", []sdk.DiscoveredDevice{b, a})

	if one != two {
		t.Fatalf("snapshot hash must be order independent: %q vs %q", one, two)
	}
	if len(one) != 64 || strings.Contains(one, ":") {
		t.Fatalf("snapshot hash must be a bare 64-hex digest, got %q", one)
	}
}

func TestInventorySyncBasePathPagination(t *testing.T) {
	fake := &fakeHTTP{responses: map[string]fakeResponse{
		"https://tools.example.net/netbox/api/dcim/devices/?limit=100": {
			body: pageJSON(2, "https://tools.example.net/netbox/api/dcim/devices/?limit=100&offset=1",
				deviceJSON(1, "sw-1.example.net", "192.0.2.1/24")),
		},
		"https://tools.example.net/netbox/api/dcim/devices/?limit=100&offset=1": {
			body: pageJSON(2, "", deviceJSON(2, "sw-2.example.net", "192.0.2.2/24")),
		},
	}}
	swapHTTP(t, fake)

	src := testSource()
	src.BaseURL = "https://tools.example.net/netbox"

	result := runInventorySyncSource(src)

	if result.Status != sdk.StatusOK {
		t.Fatalf("BASE_PATH deployment must paginate, got %v: %s", result.Status, result.Summary)
	}
	if len(result.DeviceDiscovery[0].Devices) != 2 {
		t.Fatalf("expected 2 devices across subpath pages, got %d", len(result.DeviceDiscovery[0].Devices))
	}
	if len(fake.requests) != 3 {
		t.Fatalf("expected 2 device requests + 1 site request, got %d", len(fake.requests))
	}
	if fake.requests[1].URL != "https://tools.example.net/netbox/api/dcim/devices/?limit=100&offset=1" {
		t.Fatalf("page-2 URL must not double the base path, got %q", fake.requests[1].URL)
	}
	if fake.requests[2].URL != "https://tools.example.net/netbox/api/dcim/sites/?limit=100" {
		t.Fatalf("site lookup URL must preserve base path, got %q", fake.requests[2].URL)
	}
}

func TestRunInventorySyncMisconfiguredSourcesAreNotHealthy(t *testing.T) {
	fake := &fakeHTTP{responses: map[string]fakeResponse{
		"https://good.example.com/api/dcim/devices/?limit=100": {
			body: pageJSON(1, "", deviceJSON(1, "sw-1", "10.0.0.1/24")),
		},
	}}
	swapHTTP(t, fake)

	mixed := Config{Sources: []SourceConfig{
		{SourceID: "good", BaseURL: "https://good.example.com", APIToken: "t"},
		{SourceID: "tokenless", BaseURL: "https://tokenless.example.com"},
	}}

	result := runInventorySync(mixed)
	if result.Status != sdk.StatusOK {
		t.Fatalf("healthy source must keep the run OK, got %v", result.Status)
	}
	if result.Labels["sources_misconfigured"] != "1" {
		t.Fatalf("expected sources_misconfigured=1, got %+v", result.Labels)
	}
	if !strings.Contains(result.Summary, "1/2 sources") {
		t.Fatalf("summary must not count misconfigured sources as healthy: %q", result.Summary)
	}

	allBad := Config{Sources: []SourceConfig{
		{SourceID: "a", BaseURL: "https://a.example.com"},
		{SourceID: "b"},
	}}

	result = runInventorySync(allBad)
	if result.Status != sdk.StatusUnknown {
		t.Fatalf("all-misconfigured run must be Unknown, not OK/Critical, got %v", result.Status)
	}
}

func TestBlacklistAcceptsBareIPsAndSurfacesInvalidEntries(t *testing.T) {
	fake := &fakeHTTP{responses: map[string]fakeResponse{
		"https://netbox.example.com/api/dcim/devices/?limit=100": {
			body: pageJSON(2, "",
				deviceJSON(1, "keep", "10.0.0.1/24"), deviceJSON(2, "drop", "10.0.0.2/24")),
		},
	}}
	swapHTTP(t, fake)

	src := testSource()
	src.NetworkBlacklist = []string{"10.0.0.2", "not-a-cidr"}

	result := runInventorySyncSource(src)

	discovery := result.DeviceDiscovery[0]
	if len(discovery.Devices) != 1 || discovery.Devices[0].Hostname != "keep" {
		t.Fatalf("bare-IP blacklist entry must drop its device, got %+v", discovery.Devices)
	}
	if discovery.Metadata["invalid_blacklist_entries"] != 1 {
		t.Fatalf("invalid blacklist entries must be surfaced, got %v",
			discovery.Metadata["invalid_blacklist_entries"])
	}
}

func TestDiscoveryEnvelopeMarshals(t *testing.T) {
	fake := &fakeHTTP{responses: map[string]fakeResponse{
		"https://netbox.example.com/api/dcim/devices/?limit=100": {
			body: pageJSON(1, "", deviceJSON(1, "sw-1", "10.0.0.1/24")),
		},
	}}
	swapHTTP(t, fake)

	result := runInventorySyncSource(testSource())

	payload, err := json.Marshal(result.DeviceDiscovery[0])
	if err != nil {
		t.Fatalf("envelope must marshal cleanly: %v", err)
	}
	if !strings.Contains(string(payload), "serviceradar.device_discovery.v1") {
		t.Fatalf("expected v1 schema marker in payload")
	}
}

func deviceWithSiteJSON(id int, name, ip4, siteJSON string) string {
	return fmt.Sprintf(`{
		"id": %d,
		"name": %q,
		"device_type": {"id": 1, "manufacturer": {"id": 1, "name": "ExampleNet"}, "model": "SW-1"},
		"role": {"id": 2, "name": "leaf-switch"},
		"site": %s,
		"status": {"value": "active", "label": "Active"},
		"primary_ip4": {"id": %d, "address": %q},
		"primary_ip6": null
	}`, id, name, siteJSON, id+1000, ip4)
}

func TestInventorySyncCachesSiteCoordinatesAcrossDevices(t *testing.T) {
	fake := &fakeHTTP{responses: map[string]fakeResponse{
		"https://netbox.example.net/api/dcim/devices/?limit=100": {
			body: pageJSON(6, "",
				deviceWithSiteJSON(1, "leaf-lon1-01.example.net", "192.0.2.10/24", `{"id": 10, "name": "lon1"}`),
				deviceWithSiteJSON(2, "leaf-lon1-02.example.net", "192.0.2.11/24", `{"id": 10, "name": "lon1"}`),
				deviceWithSiteJSON(3, "leaf-eq1-01.example.net", "192.0.2.12/24", `{"id": 11, "name": "eq1"}`),
				deviceWithSiteJSON(4, "leaf-pm1-01.example.net", "192.0.2.13/24", `{"id": 12, "name": "pm1"}`),
				deviceWithSiteJSON(5, "leaf-null-01.example.net", "192.0.2.14/24", `{"id": 13, "name": "null-island"}`),
				deviceWithSiteJSON(6, "leaf-oob-01.example.net", "192.0.2.15/24", `{"id": 14, "name": "out-of-bounds"}`),
			),
		},
		"https://netbox.example.net/api/dcim/sites/?limit=100": {
			body: pageJSON(5, "https://netbox.example.net/api/dcim/sites/?limit=100&offset=2",
				`{"id": 10, "name": "lon1", "slug": "lon-1", "latitude": 51.5117, "longitude": -0.0021}`,
				`{"id": 11, "name": "eq1", "slug": "eq-1", "latitude": "0.000000", "longitude": "30.125000"}`,
			),
		},
		"https://netbox.example.net/api/dcim/sites/?limit=100&offset=2": {
			body: pageJSON(5, "",
				`{"id": 12, "name": "pm1", "slug": "pm-1", "latitude": 51.5, "longitude": 0}`,
				`{"id": 13, "name": "null-island", "slug": "null-1", "latitude": 0, "longitude": 0}`,
				`{"id": 14, "name": "out-of-bounds", "slug": "oob-1", "latitude": 91.0, "longitude": -10.0}`,
			),
		},
	}}
	swapHTTP(t, fake)

	src := testSource()
	src.BaseURL = "https://netbox.example.net"
	result := runInventorySyncSource(src)
	if result.Status != sdk.StatusOK {
		t.Fatalf("expected OK result, got %v: %s", result.Status, result.Summary)
	}

	siteRequests := 0
	for _, req := range fake.requests {
		if strings.Contains(req.URL, sitesPath) {
			siteRequests++
		}
	}
	if siteRequests != 2 {
		t.Fatalf("expected one cached paginated /api/dcim/sites/ pass (2 pages across 6 devices), got %d requests", siteRequests)
	}

	devices := result.DeviceDiscovery[0].Devices
	if len(devices) != 6 {
		t.Fatalf("expected 6 devices, got %d", len(devices))
	}

	byHost := make(map[string]sdk.DiscoveredDevice, len(devices))
	for _, d := range devices {
		byHost[d.Hostname] = d
	}

	for _, tc := range []struct {
		host      string
		siteCode  string
		siteName  string
		hasCoords bool
		lat       float64
		lon       float64
	}{
		{"leaf-lon1-01.example.net", "lon-1", "lon1", true, 51.5117, -0.0021},
		{"leaf-lon1-02.example.net", "lon-1", "lon1", true, 51.5117, -0.0021},
		{"leaf-eq1-01.example.net", "eq-1", "eq1", true, 0, 30.125},
		{"leaf-pm1-01.example.net", "pm-1", "pm1", true, 51.5, 0},
		{"leaf-null-01.example.net", "null-1", "null-island", false, 0, 0},
		{"leaf-oob-01.example.net", "oob-1", "out-of-bounds", false, 0, 0},
	} {
		d := byHost[tc.host]
		if d.Location == nil {
			t.Fatalf("%s: expected non-nil location", tc.host)
		}
		if d.Location.SiteCode != tc.siteCode || d.Location.SiteName != tc.siteName {
			t.Fatalf("%s: location site = (%q, %q), want (%q, %q)",
				tc.host, d.Location.SiteCode, d.Location.SiteName, tc.siteCode, tc.siteName)
		}
		if d.Metadata["site_code"] != tc.siteCode || d.Metadata["site_name"] != tc.siteName {
			t.Fatalf("%s: metadata site = (%v, %v), want (%q, %q)",
				tc.host, d.Metadata["site_code"], d.Metadata["site_name"], tc.siteCode, tc.siteName)
		}
		if tc.hasCoords {
			if d.Location.Latitude != tc.lat || d.Location.Longitude != tc.lon {
				t.Fatalf("%s: location coords = (%v, %v), want (%v, %v)",
					tc.host, d.Location.Latitude, d.Location.Longitude, tc.lat, tc.lon)
			}
			if d.Metadata["location_source"] != "netbox" {
				t.Fatalf("%s: expected location_source=netbox, got %v", tc.host, d.Metadata["location_source"])
			}
			if d.Metadata["latitude"] != tc.lat || d.Metadata["longitude"] != tc.lon {
				t.Fatalf("%s: metadata coords = (%v, %v), want (%v, %v)",
					tc.host, d.Metadata["latitude"], d.Metadata["longitude"], tc.lat, tc.lon)
			}
		} else {
			if d.Location.Latitude != 0 || d.Location.Longitude != 0 {
				t.Fatalf("%s: expected omitted location coords, got (%v, %v)",
					tc.host, d.Location.Latitude, d.Location.Longitude)
			}
			if _, ok := d.Metadata["latitude"]; ok {
				t.Fatalf("%s: expected metadata latitude omitted, got %v", tc.host, d.Metadata["latitude"])
			}
			if _, ok := d.Metadata["longitude"]; ok {
				t.Fatalf("%s: expected metadata longitude omitted, got %v", tc.host, d.Metadata["longitude"])
			}
			if _, ok := d.Metadata["location_source"]; ok {
				t.Fatalf("%s: expected metadata location_source omitted, got %v", tc.host, d.Metadata["location_source"])
			}
		}
	}

	// Verify zero coordinates survive JSON serialization via metadata.
	raw, err := json.Marshal(byHost["leaf-eq1-01.example.net"].Metadata)
	if err != nil {
		t.Fatalf("marshal equator metadata: %v", err)
	}
	var decoded map[string]any
	if err := json.Unmarshal(raw, &decoded); err != nil {
		t.Fatalf("unmarshal equator metadata: %v", err)
	}
	latVal, ok := decoded["latitude"].(float64)
	if !ok || latVal != 0 {
		t.Fatalf("equator latitude must survive JSON round-trip as 0, got %#v", decoded["latitude"])
	}
}

func TestInventorySyncInlineSiteCoordinatesSkipSitesFetch(t *testing.T) {
	fake := &fakeHTTP{responses: map[string]fakeResponse{
		"https://netbox.example.net/api/dcim/devices/?limit=100": {
			body: pageJSON(1, "",
				deviceWithSiteJSON(1, "edge-inline-01.example.net", "198.51.100.20/24",
					`{"id": 9, "name": "inline-site", "slug": "inline-1", "latitude": 48.8566, "longitude": 2.3522}`),
			),
		},
	}}
	swapHTTP(t, fake)

	src := testSource()
	src.BaseURL = "https://netbox.example.net"
	result := runInventorySyncSource(src)
	if result.Status != sdk.StatusOK {
		t.Fatalf("expected OK result, got %v: %s", result.Status, result.Summary)
	}
	for _, req := range fake.requests {
		if strings.Contains(req.URL, sitesPath) {
			t.Fatalf("did not expect site cache request when inline coordinates are present: %s", req.URL)
		}
	}

	d := result.DeviceDiscovery[0].Devices[0]
	if d.Location == nil || d.Location.Latitude != 48.8566 || d.Location.Longitude != 2.3522 {
		t.Fatalf("expected inline coords, got %+v", d.Location)
	}
	if d.Metadata["location_source"] != "netbox" || d.Metadata["site_code"] != "inline-1" {
		t.Fatalf("unexpected metadata: %+v", d.Metadata)
	}
}

func TestInventorySyncPartialSiteFetchFailureIsNonFatal(t *testing.T) {
	fake := &fakeHTTP{responses: map[string]fakeResponse{
		"https://netbox.example.net/api/dcim/devices/?limit=100": {
			body: pageJSON(2, "",
				deviceWithSiteJSON(1, "leaf-p1.example.net", "203.0.113.10/24", `{"id": 1, "name": "site-1"}`),
				deviceWithSiteJSON(2, "leaf-p2.example.net", "203.0.113.11/24", `{"id": 2, "name": "site-2"}`),
			),
		},
		"https://netbox.example.net/api/dcim/sites/?limit=100": {
			body: pageJSON(2, "https://netbox.example.net/api/dcim/sites/?limit=100&offset=1",
				`{"id": 1, "name": "site-1", "slug": "s1", "latitude": 35.6762, "longitude": 139.6503}`,
			),
		},
		"https://netbox.example.net/api/dcim/sites/?limit=100&offset=1": {
			status: 500,
			body:   "upstream error",
		},
	}}
	swapHTTP(t, fake)

	src := testSource()
	src.BaseURL = "https://netbox.example.net"
	result := runInventorySyncSource(src)
	if result.Status != sdk.StatusOK {
		t.Fatalf("site fetch failure must not fail device sync, got %v: %s", result.Status, result.Summary)
	}
	devices := result.DeviceDiscovery[0].Devices
	if len(devices) != 2 {
		t.Fatalf("expected both devices emitted, got %d", len(devices))
	}
	if devices[0].Location == nil || devices[0].Location.Latitude != 35.6762 {
		t.Fatalf("expected page-1 site coords retained, got %+v", devices[0].Location)
	}
	if _, ok := devices[1].Metadata["latitude"]; ok {
		t.Fatalf("expected missing site-2 coords omitted, got %+v", devices[1].Metadata)
	}
}

func TestInventorySyncSiteIDMissDoesNotFallbackToNameOrSlug(t *testing.T) {
	fake := &fakeHTTP{responses: map[string]fakeResponse{
		"https://netbox.example.net/api/dcim/devices/?limit=100": {
			body: pageJSON(3, "",
				deviceWithSiteJSON(1, "leaf-missing-id.example.net", "192.0.2.30/24",
					`{"id": 99, "name": "shared-site", "slug": "shared"}`),
				deviceWithSiteJSON(2, "leaf-matching-id.example.net", "192.0.2.31/24",
					`{"id": 10, "name": "shared-site", "slug": "shared"}`),
				deviceWithSiteJSON(3, "leaf-no-id.example.net", "192.0.2.32/24",
					`{"name": "shared-site"}`),
			),
		},
		"https://netbox.example.net/api/dcim/sites/?limit=100": {
			body: pageJSON(1, "",
				`{"id": 10, "name": "shared-site", "slug": "shared", "latitude": 51.5, "longitude": -0.1}`,
			),
		},
	}}
	swapHTTP(t, fake)

	src := testSource()
	src.BaseURL = "https://netbox.example.net"
	result := runInventorySyncSource(src)
	if result.Status != sdk.StatusOK {
		t.Fatalf("expected OK result, got %v: %s", result.Status, result.Summary)
	}

	byHost := make(map[string]sdk.DiscoveredDevice)
	for _, d := range result.DeviceDiscovery[0].Devices {
		byHost[d.Hostname] = d
	}

	missed := byHost["leaf-missing-id.example.net"]
	if _, ok := missed.Metadata["latitude"]; ok {
		t.Fatalf("explicit site ID 99 miss must not inherit site 10 coordinates, got %+v", missed.Metadata)
	}
	if _, ok := missed.Metadata["longitude"]; ok {
		t.Fatalf("explicit site ID 99 miss must not inherit site 10 longitude, got %+v", missed.Metadata)
	}
	if missed.Location != nil && (missed.Location.Latitude != 0 || missed.Location.Longitude != 0) {
		t.Fatalf("explicit site ID 99 miss must omit location coordinates, got %+v", missed.Location)
	}

	matched := byHost["leaf-matching-id.example.net"]
	if matched.Location == nil || matched.Location.Latitude != 51.5 || matched.Location.Longitude != -0.1 {
		t.Fatalf("matching site ID 10 must receive site coordinates, got %+v", matched.Location)
	}

	byName := byHost["leaf-no-id.example.net"]
	if byName.Location == nil || byName.Location.Latitude != 51.5 || byName.Location.Longitude != -0.1 {
		t.Fatalf("site without explicit ID may still resolve by name, got %+v", byName.Location)
	}
}
