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

package armis

import (
	"bytes"
	"encoding/json"
	"math"
	"net"
	"net/netip"
	"sort"
	"strconv"
	"strings"
	"time"
)

type device struct {
	ID                int                        `json:"id"`
	DeviceID          int                        `json:"device_id"`
	IPAddress         string                     `json:"ipAddress"`
	IPv4Addresses     []string                   `json:"ipv4_addresses"`
	IPv6Addresses     []string                   `json:"ipv6_addresses"`
	MacAddress        string                     `json:"macAddress"`
	MacAddresses      []string                   `json:"mac_addresses"`
	Name              string                     `json:"name"`
	Names             stringList                 `json:"names"`
	Display           string                     `json:"display"`
	Type              string                     `json:"type"`
	Category          string                     `json:"category"`
	Manufacturer      string                     `json:"manufacturer"`
	Brand             string                     `json:"brand"`
	Model             string                     `json:"model"`
	OperatingSystem   string                     `json:"operatingSystem"`
	OSName            string                     `json:"os_name"`
	OSVersion         string                     `json:"os_version"`
	FirstSeen         time.Time                  `json:"firstSeen"`
	FirstSeenSnake    time.Time                  `json:"first_seen"`
	LastSeen          time.Time                  `json:"lastSeen"`
	LastSeenSnake     time.Time                  `json:"last_seen"`
	RiskLevel         int                        `json:"riskLevel"`
	RiskLevelSnake    int                        `json:"risk_level"`
	Boundaries        interface{}                `json:"boundaries"`
	Tags              []string                   `json:"tags"`
	NetworkInterfaces []map[string]interface{}   `json:"network_interfaces"`
	PurdueLevel       *float64                   `json:"purdue_level"`
	SerialNumbers     []string                   `json:"serial_numbers"`
	Site              map[string]interface{}     `json:"site"`
	Visibility        string                     `json:"visibility"`
	RawFields         map[string]json.RawMessage `json:"-"`
}

func (d *device) UnmarshalJSON(data []byte) error {
	type deviceAlias device

	var decoded deviceAlias
	if err := json.Unmarshal(data, &decoded); err != nil {
		return err
	}

	*d = device(decoded)

	var rawFields map[string]json.RawMessage
	if err := json.Unmarshal(data, &rawFields); err == nil {
		d.RawFields = rawFields
	}

	if len(d.NetworkInterfaces) == 0 {
		for _, key := range []string{"networkInterfaces", "interfaces", "networkInterface"} {
			if raw := d.rawField(key); len(raw) > 0 {
				_ = json.Unmarshal(raw, &d.NetworkInterfaces)
				if len(d.NetworkInterfaces) > 0 {
					break
				}
			}
		}
	}

	return nil
}

func (d device) rawField(key string) json.RawMessage {
	if len(d.RawFields) == 0 {
		return nil
	}

	if raw, ok := d.RawFields[key]; ok {
		return raw
	}

	normalized := normalizeMetadataFieldName(key)
	for rawKey, raw := range d.RawFields {
		if normalizeMetadataFieldName(rawKey) == normalized {
			return raw
		}
	}

	return nil
}

func (d *device) setRawField(key string, raw json.RawMessage) {
	key = strings.TrimSpace(key)
	if key == "" || len(bytes.TrimSpace(raw)) == 0 {
		return
	}

	if d.RawFields == nil {
		d.RawFields = make(map[string]json.RawMessage)
	}

	d.RawFields[key] = append(json.RawMessage(nil), raw...)
}

type stringList []string

func (l *stringList) UnmarshalJSON(data []byte) error {
	if strings.TrimSpace(string(data)) == "null" {
		*l = nil
		return nil
	}

	var values []string
	if err := json.Unmarshal(data, &values); err == nil {
		*l = values
		return nil
	}

	var value string
	if err := json.Unmarshal(data, &value); err != nil {
		return err
	}

	value = strings.TrimSpace(value)
	if value == "" {
		*l = nil
		return nil
	}

	*l = stringList{value}

	return nil
}

type searchResponse struct {
	Data struct {
		Count   int         `json:"count"`
		Next    int         `json:"next"`
		Prev    interface{} `json:"prev"`
		Results []device    `json:"results"`
		Total   searchTotal `json:"total"`
	} `json:"data"`
	Success bool `json:"success"`
}

// searchTotal is the "total" field of an Armis search response. Armis reports
// an exact count for small result sets but a non-numeric marker (for example
// "Many") once the match count passes its reporting threshold. Decoding the
// field as a plain int rejects every page of such a query, so the value is
// kept as reported and only exposed as a number when it is one. Pagination
// never depends on it; it is informational.
type searchTotal struct {
	count int
	exact bool
	label string
}

// UnmarshalJSON accepts a JSON number, a numeric string, any other string,
// or null.
func (t *searchTotal) UnmarshalJSON(data []byte) error {
	*t = searchTotal{}

	trimmed := bytes.TrimSpace(data)
	if len(trimmed) == 0 || bytes.Equal(trimmed, []byte("null")) {
		return nil
	}

	if trimmed[0] == '"' {
		var value string
		if err := json.Unmarshal(trimmed, &value); err != nil {
			return err
		}

		value = strings.TrimSpace(value)
		if count, err := strconv.Atoi(value); err == nil {
			t.count, t.exact = count, true
			return nil
		}

		t.label = value

		return nil
	}

	var number json.Number
	if err := json.Unmarshal(trimmed, &number); err != nil {
		return err
	}

	count, err := strconv.Atoi(number.String())
	if err != nil {
		t.label = number.String()
		return nil
	}

	t.count, t.exact = count, true

	return nil
}

// Exact returns the reported total and whether Armis reported an exact count.
func (t searchTotal) Exact() (int, bool) {
	return t.count, t.exact
}

// String renders the total as Armis reported it, for logging.
func (t searchTotal) String() string {
	if t.exact {
		return strconv.Itoa(t.count)
	}

	return t.label
}

type tokenResponse struct {
	Data struct {
		AccessToken string `json:"access_token"`
	} `json:"data"`
	Success bool `json:"success"`
}

func (d device) effectiveID() int {
	if d.DeviceID > 0 {
		return d.DeviceID
	}
	return d.ID
}

func (d device) effectiveRiskLevel() int {
	if d.RiskLevelSnake > 0 {
		return d.RiskLevelSnake
	}
	return d.RiskLevel
}

func (d device) effectiveFirstSeen() time.Time {
	if !d.FirstSeenSnake.IsZero() {
		return d.FirstSeenSnake
	}
	return d.FirstSeen
}

func (d device) effectiveLastSeen() time.Time {
	if !d.LastSeenSnake.IsZero() {
		return d.LastSeenSnake
	}
	return d.LastSeen
}

func (d device) primaryIP() string {
	if value := strings.TrimSpace(d.IPAddress); value != "" {
		return value
	}
	for _, value := range d.IPv4Addresses {
		if value = strings.TrimSpace(value); value != "" {
			return value
		}
	}
	for _, value := range d.IPv6Addresses {
		if value = strings.TrimSpace(value); value != "" {
			return value
		}
	}
	return ""
}

// rawMACValues joins the comma-separated macAddress field and the
// mac_addresses list into a single comma-separated value. The result is raw
// API data: the generic runtime normalization step validates each entry,
// picks the primary MAC, and drops invalid values.
func (d device) rawMACValues() string {
	values := make([]string, 0, 1+len(d.MacAddresses))
	if value := strings.TrimSpace(d.MacAddress); value != "" {
		values = append(values, value)
	}
	for _, value := range d.MacAddresses {
		if value = strings.TrimSpace(value); value != "" {
			values = append(values, value)
		}
	}
	return strings.Join(values, ",")
}

func (d device) primaryName() string {
	if value := firstNonEmpty(d.Display, d.Name); value != "" {
		return value
	}
	for _, value := range d.Names {
		if value = strings.TrimSpace(value); value != "" {
			return value
		}
	}
	return ""
}

func filterDevices(devices []device, blacklist []string) []device {
	cidrs := make([]*net.IPNet, 0, len(blacklist))
	for _, raw := range blacklist {
		_, network, err := net.ParseCIDR(strings.TrimSpace(raw))
		if err != nil {
			continue
		}
		cidrs = append(cidrs, network)
	}

	filtered := make([]device, 0, len(devices))
	for _, item := range devices {
		raw, candidates := item.addressCandidates()
		if len(candidates) == 0 {
			if raw == "" {
				filtered = append(filtered, item)
			}
			continue
		}

		allowed := make([]string, 0, len(candidates))
		for _, ip := range candidates {
			if !ipBlacklisted(ip, cidrs) {
				allowed = append(allowed, ip)
			}
		}
		if len(allowed) == 0 {
			continue
		}

		normalized := item
		normalized.IPAddress = bestAddress(allowed)
		filtered = append(filtered, normalized)
	}

	return filtered
}

// addressCandidates is every address Armis reports for the device: the split
// IPAddress, IPv4Addresses and IPv6Addresses, in that order and without
// duplicates. raw is the device's first non-empty address field, so a device
// that reports only unparseable values is told apart from one that reports none.
func (d device) addressCandidates() (string, []string) {
	fields := make([]string, 0, 1+len(d.IPv4Addresses)+len(d.IPv6Addresses))
	fields = append(fields, d.IPAddress)
	fields = append(fields, d.IPv4Addresses...)
	fields = append(fields, d.IPv6Addresses...)

	raw := ""
	seen := make(map[string]struct{})
	candidates := make([]string, 0, len(fields))
	for _, field := range fields {
		if raw == "" {
			raw = strings.TrimSpace(field)
		}
		for _, ip := range splitDeviceIPs(field) {
			if _, ok := seen[ip]; ok {
				continue
			}
			seen[ip] = struct{}{}
			candidates = append(candidates, ip)
		}
	}

	return raw, candidates
}

// bestAddress picks the device's primary address the way core's
// Identity.Address.best/1 does: the strongest candidate (a usable IPv4, then a
// routable IPv6, then a link-local only if nothing else), and only among equally
// strong candidates the lowest address. A list of never-primary values
// (loopback, unspecified) keeps its first entry, as the walk always did.
func bestAddress(candidates []string) string {
	best := ""
	bestStrength := 0
	var bestAddr netip.Addr
	for _, candidate := range candidates {
		addr, err := netip.ParseAddr(candidate)
		if err != nil {
			continue
		}
		strength := addressStrength(addr)
		if strength == 0 {
			continue
		}
		if strength > bestStrength || (strength == bestStrength && addr.Unmap().Less(bestAddr.Unmap())) {
			best, bestStrength, bestAddr = candidate, strength, addr
		}
	}
	if best == "" {
		return candidates[0]
	}
	return best
}

func privateIPv4Prefixes() []netip.Prefix {
	return []netip.Prefix{
		netip.MustParsePrefix("10.0.0.0/8"),
		netip.MustParsePrefix("172.16.0.0/12"),
		netip.MustParsePrefix("192.168.0.0/16"),
		netip.MustParsePrefix("100.64.0.0/10"),
	}
}

func uniqueLocalIPv6() netip.Prefix {
	return netip.MustParsePrefix("fc00::/7")
}

// addressStrength mirrors platform.sr_address_strength / Identity.Address.strength:
// usable IPv4 300+rank, routable IPv6 200+rank, link-local 120, never 0, where
// rank is 50 global, 40 private, 30 unique-local, 20 link-local.
func addressStrength(addr netip.Addr) int {
	addr = addr.Unmap()
	switch {
	case !addr.IsValid(), addr.IsLoopback(), addr.IsUnspecified():
		return 0
	case addr.IsLinkLocalUnicast():
		return 120
	case addr.Is4():
		for _, prefix := range privateIPv4Prefixes() {
			if prefix.Contains(addr) {
				return 340
			}
		}
		return 350
	case uniqueLocalIPv6().Contains(addr):
		return 230
	default:
		return 250
	}
}

func splitDeviceIPs(value string) []string {
	fields := strings.FieldsFunc(value, func(r rune) bool {
		return r == ',' || r == ';' || r == '\n' || r == '\t' || r == ' '
	})
	ips := make([]string, 0, len(fields))

	for _, field := range fields {
		candidate := strings.TrimSpace(field)
		if candidate == "" {
			continue
		}

		if ip := net.ParseIP(candidate); ip != nil {
			ips = append(ips, ip.String())
			continue
		}

		if ip, _, err := net.ParseCIDR(candidate); err == nil {
			ips = append(ips, ip.String())
		}
	}

	return ips
}

func ipBlacklisted(value string, cidrs []*net.IPNet) bool {
	if len(cidrs) == 0 {
		return false
	}

	ip := net.ParseIP(value)
	if ip == nil {
		return false
	}

	for _, network := range cidrs {
		if network.Contains(ip) {
			return true
		}
	}

	return false
}

func firstNonEmpty(values ...string) string {
	for _, value := range values {
		if value = strings.TrimSpace(value); value != "" {
			return value
		}
	}
	return ""
}

func boundaryNames(value interface{}) []string {
	if value == nil {
		return nil
	}

	if text, ok := value.(string); ok {
		var decoded interface{}
		if err := json.Unmarshal([]byte(text), &decoded); err == nil {
			return boundaryNames(decoded)
		}
		return nil
	}

	var names []string
	switch typed := value.(type) {
	case []interface{}:
		for _, item := range typed {
			names = append(names, boundaryNames(item)...)
		}
	case []map[string]interface{}:
		for _, item := range typed {
			names = append(names, boundaryNames(item)...)
		}
	case map[string]interface{}:
		if name, ok := typed["name"].(string); ok && strings.TrimSpace(name) != "" {
			names = append(names, strings.TrimSpace(name))
		}
	}

	return uniqueStrings(names)
}

func sortedMapKeys(value map[string]interface{}) []string {
	keys := make([]string, 0, len(value))
	for key := range value {
		keys = append(keys, key)
	}
	sort.Strings(keys)
	return keys
}

func uniqueStrings(values []string) []string {
	if len(values) == 0 {
		return nil
	}

	seen := make(map[string]struct{}, len(values))
	result := make([]string, 0, len(values))
	for _, value := range values {
		value = strings.TrimSpace(value)
		if value == "" {
			continue
		}
		if _, ok := seen[value]; ok {
			continue
		}
		seen[value] = struct{}{}
		result = append(result, value)
	}
	return result
}

func compactJSONValue(value interface{}) string {
	if value == nil {
		return ""
	}
	if text, ok := value.(string); ok {
		return strings.TrimSpace(text)
	}
	data, err := json.Marshal(value)
	if err != nil || string(data) == "null" || string(data) == "{}" || string(data) == "[]" {
		return ""
	}
	return string(data)
}

type siteLocation struct {
	SiteCode  string
	SiteName  string
	Latitude  float64
	Longitude float64
	HasCoords bool
}

func (d device) siteLocation() siteLocation {
	if len(d.Site) == 0 {
		return siteLocation{}
	}

	nested, _ := d.Site["location"].(map[string]interface{})

	loc := siteLocation{
		SiteCode: firstNonEmpty(
			mapString(d.Site, "site_code", "siteCode", "code"),
			mapString(nested, "site_code", "siteCode", "code"),
		),
		SiteName: firstNonEmpty(
			mapString(d.Site, "site_name", "siteName", "name"),
			mapString(nested, "site_name", "siteName", "name"),
		),
	}

	lat, latOK := mapCoord(d.Site, "latitude", "lat")
	lon, lonOK := mapCoord(d.Site, "longitude", "lon", "lng")
	if (!latOK || !lonOK) && len(nested) > 0 {
		if !latOK {
			lat, latOK = mapCoord(nested, "latitude", "lat")
		}
		if !lonOK {
			lon, lonOK = mapCoord(nested, "longitude", "lon", "lng")
		}
	}

	if latOK && lonOK && validCoordinates(lat, lon) {
		if lat == 0 {
			lat = 0
		}
		if lon == 0 {
			lon = 0
		}
		loc.Latitude = lat
		loc.Longitude = lon
		loc.HasCoords = true
	}

	return loc
}

func mapString(m map[string]interface{}, keys ...string) string {
	for _, key := range keys {
		if raw, ok := m[key]; ok {
			if value, ok := raw.(string); ok {
				if trimmed := strings.TrimSpace(value); trimmed != "" {
					return trimmed
				}
			}
		}
	}
	return ""
}

func mapCoord(m map[string]interface{}, keys ...string) (float64, bool) {
	for _, key := range keys {
		raw, ok := m[key]
		if !ok || raw == nil {
			continue
		}
		if value, ok := parseCoordValue(raw); ok {
			return value, true
		}
	}
	return 0, false
}

func parseCoordValue(raw interface{}) (float64, bool) {
	var value float64
	switch v := raw.(type) {
	case float64:
		value = v
	case float32:
		value = float64(v)
	case int:
		value = float64(v)
	case int64:
		value = float64(v)
	case uint:
		value = float64(v)
	case uint64:
		value = float64(v)
	case json.Number:
		parsed, err := v.Float64()
		if err != nil {
			return 0, false
		}
		value = parsed
	case string:
		trimmed := strings.TrimSpace(v)
		if trimmed == "" {
			return 0, false
		}
		parsed, err := strconv.ParseFloat(trimmed, 64)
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

func validCoordinates(lat, lon float64) bool {
	if math.IsNaN(lat) || math.IsInf(lat, 0) || math.IsNaN(lon) || math.IsInf(lon, 0) {
		return false
	}
	if lat < -90 || lat > 90 || lon < -180 || lon > 180 {
		return false
	}
	return !(lat == 0 && lon == 0)
}
