// netbox is the NetBox device-inventory WASM plugin for ServiceRadar.
//
// A scheduled `inventory_sync` assignment walks one or more NetBox instances'
// /api/dcim/devices/ listings (DRF pagination) and emits one DeviceDiscovery
// envelope per configured source into the existing agent -> gateway -> DIRE
// pipeline. Envelopes carry the generic inventory-snapshot contract
// (snapshot_complete + source_instance + collection_id + reference_hash) so
// core's DeviceSourceObservationIngestor can mark devices absent when a
// complete snapshot omits them; a source that fails during pagination emits
// nothing, and rows that fail to parse mark the snapshot incomplete, so a
// bad pull can never retire devices.
//
// This plugin replaces the native sync-source driver that was dropped in the
// Jan 2026 sync rearchitecture; integrations run as sandboxed wasm plugins
// rather than agent-baked drivers.
package main

import (
	"crypto/sha256"
	"encoding/json"
	"errors"
	"fmt"
	"math"
	"net"
	"net/http"
	"net/netip"
	"net/url"
	"sort"
	"strconv"
	"strings"
	"time"

	"github.com/carverauto/serviceradar-sdk-go/v2/sdk"
	"github.com/tidwall/gjson"
)

const (
	sourceType = "netbox"

	devicesPath = "/api/dcim/devices/"
	sitesPath   = "/api/dcim/sites/"

	defaultPageSize  = 100
	maxPageSize      = 1000
	defaultTimeoutMS = 30000

	// maxDevices bounds one source's snapshot. Scheduled submit_result
	// payloads are capped at 2 MiB by the agent runtime and a mapped device
	// serializes to ~700 bytes, so ~2900 devices is the hard ceiling; 2000
	// leaves headroom for the envelope, labels, and multi-source results.
	// Larger instances fail loudly on the first page rather than truncating.
	maxDevices = 2000

	// maxSites bounds the per-cycle site coordinate cache walk.
	maxSites = 2000
)

// netboxHTTP is package-level so tests can swap it for a fake.
var netboxHTTP httpClient = &sdk.HTTPClient{MaxResponseBytes: sdk.MaxHTTPResponseBytes}

// errNetboxRequestFailed is the only error allowed to cross the NetBox HTTP
// boundary; response text is never retained in a plugin result.
var errNetboxRequestFailed = errors.New("NetBox request failed")

type httpClient interface {
	Do(sdk.HTTPRequest) (*sdk.HTTPResponse, error)
}

// SourceConfig describes one NetBox instance to sync.
type SourceConfig struct {
	// SourceID scopes device identities and the snapshot source_instance;
	// it must stay stable for the lifetime of the source.
	SourceID   string `json:"source_id"`
	SourceName string `json:"source_name"`
	// BaseURL is the NetBox base URL, e.g. https://netbox.example.com or
	// https://tools.example.com/netbox (BASE_PATH deployments supported).
	BaseURL string `json:"base_url"`
	// APIToken is sent as `Authorization: Token <value>`.
	APIToken           string `json:"api_token"`
	PageSize           int    `json:"page_size"`
	TimeoutMS          int    `json:"timeout_ms"`
	InsecureSkipVerify bool   `json:"insecure_skip_verify"`
	// NetworkBlacklist drops devices whose primary IP falls in these CIDRs
	// (bare IPs are treated as single-host entries).
	NetworkBlacklist []string `json:"network_blacklist"`
}

// Config is what the agent runtime hands to the plugin via get_config. A
// sources list is the primary shape; the flat fields keep single-source
// manual assignments simple.
type Config struct {
	Sources []SourceConfig `json:"sources"`

	SourceID           string   `json:"source_id"`
	SourceName         string   `json:"source_name"`
	BaseURL            string   `json:"base_url"`
	APIToken           string   `json:"api_token"`
	PageSize           int      `json:"page_size"`
	TimeoutMS          int      `json:"timeout_ms"`
	InsecureSkipVerify bool     `json:"insecure_skip_verify"`
	NetworkBlacklist   []string `json:"network_blacklist"`
}

// sourceConfigs returns the sources to sync. A flat source counts as
// configured as soon as any of its identifying fields is set, so a source that
// is only half-configured reaches runInventorySyncSource and is reported by the
// field it is missing rather than as "no source configured".
func (c Config) sourceConfigs() []SourceConfig {
	if len(c.Sources) > 0 {
		return c.Sources
	}

	if c.BaseURL == "" && c.APIToken == "" && c.SourceID == "" && c.SourceName == "" {
		return nil
	}

	return []SourceConfig{{
		SourceID:           c.SourceID,
		SourceName:         c.SourceName,
		BaseURL:            c.BaseURL,
		APIToken:           c.APIToken,
		PageSize:           c.PageSize,
		TimeoutMS:          c.TimeoutMS,
		InsecureSkipVerify: c.InsecureSkipVerify,
		NetworkBlacklist:   c.NetworkBlacklist,
	}}
}

//export inventory_sync
func inventory_sync() {
	primeTinyGoJSON()

	_ = sdk.Execute(func() (*sdk.Result, error) {
		raw, err := loadRawConfigBytes()
		if err != nil {
			return sdk.Unknown("NetBox configuration could not be loaded"), nil
		}

		return inventorySyncFromRawConfig(raw), nil
	})
}

// inventorySyncFromRawConfig is the entrypoint body minus the host config
// read, so the parse-failure branch is reachable from a test without a wasm
// host.
func inventorySyncFromRawConfig(raw []byte) *sdk.Result {
	cfg, err := decodeConfig(raw)
	if err != nil {
		return sdk.Unknown("NetBox configuration could not be parsed")
	}

	return runInventorySync(cfg)
}

func runInventorySync(cfg Config) *sdk.Result {
	sources := cfg.sourceConfigs()
	if len(sources) == 0 {
		return sdk.Unknown(
			"NetBox inventory_sync has no source configured: set base_url and api_token, " +
				"or attach a NetBox credential rule",
		)
	}

	if len(sources) == 1 {
		return runInventorySyncSource(sources[0])
	}

	totalDevices := 0
	criticals := 0
	misconfigured := 0
	result := sdk.Ok("")

	for i := range sources {
		sourceResult := runInventorySyncSource(sources[i])
		switch sourceResult.Status {
		case sdk.StatusCritical:
			criticals++
			continue
		case sdk.StatusOK:
		default:
			// Unknown: misconfigured source (missing url/token). It emits
			// no snapshot and must not read as healthy.
			misconfigured++
			continue
		}

		for _, discovery := range sourceResult.DeviceDiscovery {
			totalDevices += len(discovery.Devices)
			result.AddDeviceDiscovery(discovery)
		}
	}

	healthy := len(sources) - criticals - misconfigured
	summary := fmt.Sprintf(
		"NetBox inventory_sync: %d devices on %d/%d sources",
		totalDevices, healthy, len(sources),
	)

	switch {
	case healthy == 0 && criticals > 0:
		result = sdk.Critical(summary)
	case healthy == 0:
		result = sdk.Unknown(summary)
	default:
		// Partial success stays StatusOK so the healthy sources'
		// DeviceDiscovery is never gated out of ingestion by a non-OK
		// status; the degradation is surfaced via the summary and labels.
		result.SetSummary(summary)
	}

	result.WithLabel("sources", strconv.Itoa(len(sources)))
	result.WithLabel("sources_failed", strconv.Itoa(criticals))
	result.WithLabel("sources_misconfigured", strconv.Itoa(misconfigured))
	result.WithLabel("devices", strconv.Itoa(totalDevices))
	return result
}

func runInventorySyncSource(src SourceConfig) *sdk.Result {
	sourceID := normalizeSourceInstance(src.SourceID, src.BaseURL)
	if strings.TrimSpace(src.BaseURL) == "" {
		return sdk.Unknown("NetBox source " + sourceID + " has no base_url configured")
	}

	origin, basePath, err := splitBaseURL(src.BaseURL)
	if err != nil {
		return sdk.Unknown("NetBox source " + sourceID + " has an invalid base_url: " + err.Error())
	}
	if strings.TrimSpace(src.APIToken) == "" {
		return sdk.Unknown("NetBox source " + sourceID + " has no api_token configured")
	}

	now := time.Now().UTC()
	discovery := sdk.NewDeviceDiscovery(sourceType)
	discovery.ObservedAt = now.Format(time.RFC3339Nano)
	discovery.CollectionID = fmt.Sprintf("netbox-%s-%d", sourceID, now.UnixNano())
	discovery.Metadata = map[string]any{
		"source_instance": sourceID,
		"source_id":       sourceID,
	}
	if src.SourceName != "" {
		discovery.Metadata["source_name"] = src.SourceName
	}

	rows, err := listDevices(src, origin, basePath)
	if err != nil {
		// Never emit a partial snapshot: with no envelope, the previous
		// complete snapshot's observations stay authoritative.
		return sdk.Critical("NetBox inventory_sync failed for " + sourceID + ": " + err.Error())
	}

	blacklist, invalidBlacklist := parseBlacklist(src.NetworkBlacklist)
	for _, entry := range invalidBlacklist {
		sdk.Log.Warn("NetBox source " + sourceID + " ignoring invalid network_blacklist entry: " + entry)
	}

	complete := true
	skippedNoIP := 0
	var sites *siteCache

	for _, row := range rows {
		item := gjson.ParseBytes(row)
		id := item.Get("id").Int()
		if id <= 0 {
			complete = false
			continue
		}

		ip := primaryIP(item)
		if ip == "" {
			// Devices without a primary IP are a normal NetBox state,
			// not a snapshot defect; they are consistently omitted.
			skippedNoIP++
			continue
		}

		if ipBlacklisted(ip, blacklist) {
			continue
		}

		if sites == nil && deviceNeedsSiteLookup(item) {
			sites = fetchSiteCache(src, origin, basePath, sourceID)
		}

		discovery.AddDevice(buildDiscoveredDevice(sourceID, item, id, ip, sites))
	}

	// reference_hash is the snapshot content hash the observation ingestor
	// requires for complete snapshots (bare 64-hex sha256).
	discovery.ReferenceHash = snapshotHash(sourceID, discovery.Devices)
	discovery.Metadata["snapshot_complete"] = complete
	discovery.Metadata["device_count"] = len(discovery.Devices)
	discovery.Metadata["devices_without_primary_ip"] = skippedNoIP
	if len(invalidBlacklist) > 0 {
		discovery.Metadata["invalid_blacklist_entries"] = len(invalidBlacklist)
	}

	summary := fmt.Sprintf(
		"NetBox inventory_sync: %d devices from %s",
		len(discovery.Devices), nonEmpty(src.SourceName, sourceID),
	)

	result := sdk.Ok(summary)
	result.WithDeviceDiscovery(*discovery)
	result.WithLabel("source_id", sourceID)
	result.WithLabel("devices", strconv.Itoa(len(discovery.Devices)))
	result.WithLabel("snapshot_complete", strconv.FormatBool(complete))
	return result
}

// splitBaseURL separates the configured base URL into its origin
// (scheme://host[:port]) and optional path prefix (BASE_PATH deployments).
// Pagination links carry the full server path, so follow-up requests join
// origin + link path; only the first request appends basePath itself.
func splitBaseURL(baseURL string) (origin, basePath string, err error) {
	trimmed := strings.TrimSpace(baseURL)
	if trimmed == "" {
		return "", "", errors.New("empty base url")
	}

	parsed, err := url.Parse(trimmed)
	if err != nil {
		return "", "", err
	}
	if parsed.Scheme != "http" && parsed.Scheme != "https" {
		return "", "", errors.New("base url must be http or https")
	}
	if parsed.Host == "" {
		return "", "", errors.New("base url has no host")
	}

	return parsed.Scheme + "://" + parsed.Host, strings.TrimRight(parsed.Path, "/"), nil
}

type netboxSite struct {
	ID        int64
	Name      string
	Slug      string
	Latitude  float64
	Longitude float64
	HasCoords bool
}

type siteCache struct {
	byID   map[int64]netboxSite
	bySlug map[string]netboxSite
	byName map[string]netboxSite
}

func (c *siteCache) lookup(id int64, slug, name string) (netboxSite, bool) {
	if c == nil {
		return netboxSite{}, false
	}
	if id > 0 {
		if site, ok := c.byID[id]; ok {
			return site, true
		}
	}
	if key := strings.ToLower(strings.TrimSpace(slug)); key != "" {
		if site, ok := c.bySlug[key]; ok {
			return site, true
		}
	}
	if key := strings.ToLower(strings.TrimSpace(name)); key != "" {
		if site, ok := c.byName[key]; ok {
			return site, true
		}
	}
	return netboxSite{}, false
}

func (c *siteCache) add(site netboxSite) {
	if site.ID > 0 {
		c.byID[site.ID] = site
	}
	if key := strings.ToLower(strings.TrimSpace(site.Slug)); key != "" {
		c.bySlug[key] = site
	}
	if key := strings.ToLower(strings.TrimSpace(site.Name)); key != "" {
		c.byName[key] = site
	}
}

func deviceNeedsSiteLookup(item gjson.Result) bool {
	if item.Get("site.id").Int() <= 0 &&
		strings.TrimSpace(item.Get("site.slug").String()) == "" &&
		strings.TrimSpace(item.Get("site.name").String()) == "" {
		return false
	}
	if strings.TrimSpace(item.Get("site.slug").String()) == "" {
		return true
	}
	return !hasNonNullField(item.Get("site.latitude")) || !hasNonNullField(item.Get("site.longitude"))
}

func hasNonNullField(r gjson.Result) bool {
	return r.Exists() && r.Type != gjson.Null
}

// fetchSiteCache performs one paginated /api/dcim/sites/ catalog pass per sync
// cycle and caches results in memory across all devices (never per-device HTTP
// requests). Failures and partial pagination errors log a warning and keep
// whatever sites were fetched so device discovery still succeeds.
func fetchSiteCache(src SourceConfig, origin, basePath, sourceID string) *siteCache {
	cache := &siteCache{
		byID:   make(map[int64]netboxSite),
		bySlug: make(map[string]netboxSite),
		byName: make(map[string]netboxSite),
	}

	rows, err := listPaginated(src, origin, basePath, sitesPath, maxSites, "site", true)
	if err != nil {
		sdk.Log.Warn("NetBox source " + sourceID + " site lookup failed: " + err.Error())
	}

	for _, row := range rows {
		item := gjson.ParseBytes(row)
		lat, lon, hasCoords := parseCoordinates(item.Get("latitude"), item.Get("longitude"))
		cache.add(netboxSite{
			ID:        item.Get("id").Int(),
			Name:      strings.TrimSpace(item.Get("name").String()),
			Slug:      strings.TrimSpace(item.Get("slug").String()),
			Latitude:  lat,
			Longitude: lon,
			HasCoords: hasCoords,
		})
	}

	return cache
}

// listDevices walks the DRF-paginated device listing, returning every result
// row. Any transport, status, decode, or consistency failure aborts the walk;
// the caller treats that as "emit nothing".
func listDevices(src SourceConfig, origin, basePath string) ([]json.RawMessage, error) {
	return listPaginated(src, origin, basePath, devicesPath, maxDevices, "device", false)
}

func listPaginated(
	src SourceConfig,
	origin, basePath, resourcePath string,
	maxItems int,
	label string,
	keepPartial bool,
) ([]json.RawMessage, error) {
	size := src.PageSize
	if size <= 0 {
		size = defaultPageSize
	}
	if size > maxPageSize {
		size = maxPageSize
	}

	// Bound pages proportionally to the item bound so small page sizes
	// cannot starve legitimate inventories, while a hostile server that
	// keeps returning next links still terminates.
	pageBound := maxItems/size + 2

	var (
		all   []json.RawMessage
		total int64
	)

	next := basePath + resourcePath + "?limit=" + strconv.Itoa(size)
	pagesWalked := 0

	partial := func(err error) ([]json.RawMessage, error) {
		if keepPartial {
			return all, err
		}
		return nil, err
	}

	for next != "" {
		if pagesWalked >= pageBound {
			return partial(fmt.Errorf("pagination exceeded %d pages", pageBound))
		}

		body, err := getJSON(src, origin+next)
		if err != nil {
			return partial(err)
		}

		page := gjson.ParseBytes(body)
		if !page.Get("results").Exists() {
			return partial(errors.New(label + " listing response has no results field"))
		}

		count := page.Get("count").Int()
		if pagesWalked == 0 {
			total = count
			if total > int64(maxItems) {
				return partial(fmt.Errorf("%s count %d exceeds bound %d", label, total, maxItems))
			}
		} else if count != total {
			return partial(errors.New(label + " count changed during pagination"))
		}

		results := page.Get("results").Array()
		if int64(len(all)+len(results)) > total {
			return partial(errors.New(label + " results exceed the reported count"))
		}

		rawNext := page.Get("next").String()
		if len(results) == 0 && rawNext != "" {
			return partial(errors.New("empty non-terminal " + label + " page"))
		}

		for _, row := range results {
			all = append(all, json.RawMessage(row.Raw))
		}
		pagesWalked++

		// NetBox returns `next` absolute ("https://host/netbox/api/...")
		// or null. The origin is always stripped so the walk can never be
		// redirected off the configured instance; the retained path keeps
		// any BASE_PATH prefix.
		next = relativizePath(rawNext)
		if rawNext != "" && next == "" {
			return partial(errors.New("invalid pagination link"))
		}
	}

	if int64(len(all)) != total {
		return partial(fmt.Errorf("pagination returned %d of %d %ss", len(all), total, label))
	}

	return all, nil
}

func parseCoordinates(latResult, lonResult gjson.Result) (lat, lon float64, ok bool) {
	lat, latOK := parseCoord(latResult)
	lon, lonOK := parseCoord(lonResult)
	if !latOK || !lonOK {
		return 0, 0, false
	}
	if lat < -90 || lat > 90 || lon < -180 || lon > 180 {
		return 0, 0, false
	}
	if lat == 0 && lon == 0 {
		return 0, 0, false
	}
	// Normalize negative zero so serialized metadata is always "0".
	if lat == 0 {
		lat = 0
	}
	if lon == 0 {
		lon = 0
	}
	return lat, lon, true
}

func parseCoord(r gjson.Result) (float64, bool) {
	if !hasNonNullField(r) {
		return 0, false
	}

	var value float64
	switch r.Type {
	case gjson.Number:
		value = r.Float()
	case gjson.String:
		raw := strings.TrimSpace(r.String())
		if raw == "" {
			return 0, false
		}
		parsed, err := strconv.ParseFloat(raw, 64)
		if err != nil {
			return 0, false
		}
		value = parsed
	default:
		return 0, false
	}

	if math.IsNaN(value) || math.IsInf(value, 0) {
		return 0, false
	}

	return value, true
}

func getJSON(src SourceConfig, requestURL string) ([]byte, error) {
	timeoutMS := src.TimeoutMS
	if timeoutMS <= 0 {
		timeoutMS = defaultTimeoutMS
	}

	req := sdk.HTTPRequest{
		Method: http.MethodGet,
		URL:    requestURL,
		Headers: map[string]string{
			"Authorization": "Token " + src.APIToken,
			"Accept":        "application/json",
		},
		TimeoutMS:          timeoutMS,
		InsecureSkipVerify: src.InsecureSkipVerify,
	}

	resp, err := netboxHTTP.Do(req)
	if err != nil {
		return nil, errNetboxRequestFailed
	}
	if resp.Status < 200 || resp.Status >= 300 {
		return nil, fmt.Errorf("%w: status %d", errNetboxRequestFailed, resp.Status)
	}

	return resp.Body, nil
}

// relativizePath turns a pagination link into an origin-relative path
// (retaining any BASE_PATH prefix the server includes).
func relativizePath(next string) string {
	switch {
	case next == "":
		return ""
	case strings.HasPrefix(next, "/") && !strings.HasPrefix(next, "//"):
		return next
	case strings.HasPrefix(next, "https://"):
		i := strings.Index(next[len("https://"):], "/")
		if i < 0 {
			return ""
		}
		return next[len("https://")+i:]
	case strings.HasPrefix(next, "http://"):
		i := strings.Index(next[len("http://"):], "/")
		if i < 0 {
			return ""
		}
		return next[len("http://")+i:]
	default:
		return ""
	}
}

// primaryIP is the device's primary address from NetBox's primary_ip4 and
// primary_ip6: the IPv4 only when it is a usable (routable) IPv4, otherwise the
// routable IPv6, otherwise a link-local, so a link-local-only device still has
// one. NetBox reports addresses in CIDR form ("10.0.0.5/24"); the result is
// the bare address. It ranks the two the way core's Identity.Address.strength/1
// does.
func primaryIP(item gjson.Result) string {
	best := ""
	bestStrength := 0
	for _, field := range []string{"primary_ip4.address", "primary_ip6.address"} {
		address, _, _ := strings.Cut(strings.TrimSpace(item.Get(field).String()), "/")
		addr := net.ParseIP(address)
		if addr == nil {
			continue
		}
		if strength := addressStrength(addr); strength > bestStrength {
			best, bestStrength = strings.ToLower(address), strength
		}
	}

	return best
}

// addressStrength mirrors core's platform.sr_address_strength: usable IPv4
// 300+rank, routable IPv6 200+rank, link-local 120, never 0, where rank is 50
// global, 40 private, 30 unique-local.
//
// It reads the address bytes of a net.IP, never a netip.Addr or a package-level
// address value: the agent calls the plugin without WASI _start, so netip's
// package-initialized family handles stay zero and every netip.Addr reads as
// invalid (IsValid false, Is4 true, String "invalid IP").
func addressStrength(addr net.IP) int {
	if v4 := addr.To4(); v4 != nil {
		switch {
		case v4[0] == 127, v4[0] == 0 && v4[1] == 0 && v4[2] == 0 && v4[3] == 0:
			return 0
		case addr.IsLinkLocalUnicast():
			return 120
		// 100.64.0.0/10 (shared address space) ranks with the RFC 1918 ranges.
		case addr.IsPrivate(), v4[0] == 100 && v4[1]&0xc0 == 64:
			return 340
		default:
			return 350
		}
	}
	if len(addr) != net.IPv6len {
		return 0
	}
	switch {
	case isZeroBytes(addr[:15]) && addr[15] <= 1: // :: and ::1
		return 0
	case addr.IsLinkLocalUnicast():
		return 120
	case addr.IsPrivate(): // fc00::/7
		return 230
	default:
		return 250
	}
}

func isZeroBytes(b []byte) bool {
	for _, v := range b {
		if v != 0 {
			return false
		}
	}
	return true
}

// parseBlacklist accepts CIDRs and bare addresses (treated as single-host
// prefixes). Entries that parse as neither are returned so the caller can
// surface them instead of silently ingesting devices the operator excluded.
func parseBlacklist(entries []string) (prefixes []netip.Prefix, invalid []string) {
	prefixes = make([]netip.Prefix, 0, len(entries))
	for _, raw := range entries {
		trimmed := strings.TrimSpace(raw)
		if trimmed == "" {
			continue
		}

		if prefix, err := netip.ParsePrefix(trimmed); err == nil {
			prefixes = append(prefixes, prefix)
			continue
		}
		if addr, err := netip.ParseAddr(trimmed); err == nil {
			prefixes = append(prefixes, netip.PrefixFrom(addr, addr.BitLen()))
			continue
		}

		invalid = append(invalid, trimmed)
	}

	return prefixes, invalid
}

func ipBlacklisted(ip string, blacklist []netip.Prefix) bool {
	if len(blacklist) == 0 {
		return false
	}

	addr, err := netip.ParseAddr(ip)
	if err != nil {
		return false
	}

	for _, prefix := range blacklist {
		if prefix.Contains(addr) {
			return true
		}
	}

	return false
}

// buildDiscoveredDevice maps one NetBox device row to a DiscoveredDevice.
//
// Identity metadata is source-scoped on purpose: two NetBox instances both
// containing device id 42 must never mint the same strong identifier (the
// armis_device_id over-merge class). integration_id carries the required
// "netbox:" source prefix for snapshot activation; the bare metadata keys
// (role, site, status) feed the device UI provenance card.
func buildDiscoveredDevice(
	sourceID string,
	item gjson.Result,
	id int64,
	ip string,
	sites *siteCache,
) sdk.DiscoveredDevice {
	netboxID := strconv.FormatInt(id, 10)
	deviceID := fmt.Sprintf("netbox:%s:device:%s", sourceID, netboxID)
	role := firstString(item, "role.name", "device_role.name")
	siteID := item.Get("site.id").Int()
	siteName := strings.TrimSpace(item.Get("site.name").String())
	siteCode := strings.TrimSpace(item.Get("site.slug").String())
	inlineLat := item.Get("site.latitude")
	inlineLon := item.Get("site.longitude")
	inlineCoordsPresent := hasNonNullField(inlineLat) && hasNonNullField(inlineLon)
	lat, lon, hasCoords := parseCoordinates(inlineLat, inlineLon)

	if sites != nil {
		if cached, ok := sites.lookup(siteID, siteCode, siteName); ok {
			if siteName == "" {
				siteName = cached.Name
			}
			if siteCode == "" {
				siteCode = cached.Slug
			}
			if !inlineCoordsPresent && cached.HasCoords {
				lat, lon, hasCoords = cached.Latitude, cached.Longitude, true
			}
		}
	}

	status := item.Get("status.value").String()
	manufacturer := item.Get("device_type.manufacturer.name").String()
	model := item.Get("device_type.model").String()

	metadata := map[string]any{
		"integration_type": sourceType,
		"integration_id":   deviceID,
		"netbox_device_id": sourceID + ":" + netboxID,
	}
	putNonEmpty(metadata, "role", role)
	putNonEmpty(metadata, "site", siteName)
	putNonEmpty(metadata, "site_name", siteName)
	putNonEmpty(metadata, "site_code", siteCode)
	if hasCoords {
		// Mirror valid coordinates into metadata as well because the SDK's
		// DeviceLocation fields carry json:",omitempty", which would otherwise
		// drop 0 on the equator (0, lon) or prime meridian (lat, 0).
		metadata["latitude"] = lat
		metadata["longitude"] = lon
		metadata["location_source"] = sourceType
	}
	putNonEmpty(metadata, "status", status)
	putNonEmpty(metadata, "manufacturer", manufacturer)
	putNonEmpty(metadata, "model", model)
	putNonEmpty(metadata, "description", item.Get("description").String())
	putNonEmpty(metadata, "netbox_created", item.Get("created").String())
	putNonEmpty(metadata, "netbox_last_updated", item.Get("last_updated").String())

	device := sdk.DiscoveredDevice{
		DeviceID:   deviceID,
		Hostname:   item.Get("name").String(),
		IP:         ip,
		VendorName: manufacturer,
		Model:      model,
		Type:       "device",
		Role:       role,
		Status:     status,
		Labels: map[string]string{
			"provider":  sourceType,
			"source_id": sourceID,
		},
		Metadata: metadata,
	}

	if siteName != "" || siteCode != "" || hasCoords {
		loc := &sdk.DeviceLocation{
			SiteCode: siteCode,
			SiteName: siteName,
		}
		if hasCoords {
			loc.Latitude = lat
			loc.Longitude = lon
		}
		device.Location = loc
	}

	return device
}

func firstString(item gjson.Result, paths ...string) string {
	for _, path := range paths {
		if value := item.Get(path).String(); value != "" {
			return value
		}
	}

	return ""
}

func putNonEmpty(metadata map[string]any, key, value string) {
	if value != "" {
		metadata[key] = value
	}
}

// normalizeSourceInstance produces a stable identifier matching core's
// source_instance constraint (^[a-z0-9][a-z0-9_.-]{0,127}$).
func normalizeSourceInstance(sourceID, baseURL string) string {
	raw := strings.ToLower(strings.TrimSpace(sourceID))
	if raw == "" {
		raw = strings.ToLower(strings.TrimSpace(baseURL))
		raw = strings.TrimPrefix(raw, "https://")
		raw = strings.TrimPrefix(raw, "http://")
	}

	var b strings.Builder
	for _, r := range raw {
		switch {
		case r >= 'a' && r <= 'z', r >= '0' && r <= '9', r == '_', r == '.', r == '-':
			b.WriteRune(r)
		default:
			b.WriteByte('-')
		}
	}

	normalized := strings.Trim(b.String(), "-.")
	if normalized == "" || !isAlnum(rune(normalized[0])) {
		normalized = "netbox-" + normalized
		normalized = strings.Trim(normalized, "-.")
	}
	if len(normalized) > 128 {
		normalized = normalized[:128]
	}

	return normalized
}

func isAlnum(r rune) bool {
	return (r >= 'a' && r <= 'z') || (r >= '0' && r <= '9')
}

// snapshotHash is the envelope reference_hash: a bare 64-hex sha256 over the
// device set, order independent, as required by the observation ingestor's
// content-hash pattern.
func snapshotHash(sourceID string, devices []sdk.DiscoveredDevice) string {
	ordered := append([]sdk.DiscoveredDevice(nil), devices...)
	sort.Slice(ordered, func(i, j int) bool {
		return ordered[i].DeviceID < ordered[j].DeviceID
	})

	canonical, err := json.Marshal(struct {
		SourceID string                 `json:"source_id"`
		Devices  []sdk.DiscoveredDevice `json:"devices"`
	}{SourceID: sourceID, Devices: ordered})
	if err != nil {
		canonical = []byte(sourceID)
	}
	digest := sha256.Sum256(canonical)

	return fmt.Sprintf("%x", digest[:])
}

func nonEmpty(values ...string) string {
	for _, value := range values {
		if value != "" {
			return value
		}
	}

	return ""
}

// primeTinyGoJSON registers types we'll marshal so TinyGo's reflection-free
// JSON support pulls them in. Mirrors the awx/proxmox plugin pattern.
func primeTinyGoJSON() {
	_, _ = json.Marshal(map[string]any{"n": 0})
	_, _ = json.Marshal(sdk.DiscoveredDevice{})
}

func main() {}
