package main

import (
	"encoding/json"
	"errors"
	"math"
	"net/http"
	"strconv"
	"strings"
	"time"

	"github.com/carverauto/serviceradar-sdk-go/v2/sdk"
	"github.com/tidwall/gjson"
)

const (
	tryfiAPIBase         = "https://api.tryfi.com"
	tryfiUserAgent       = "serviceradar-tryfi/0.1.0"
	tryfiHouseholdsQuery = `query CurrentUserHouseholds { currentUser { userHouseholds { household { id name pets { id name homeLocation { city state cityState } device { id info lastConnectionState { __typename ... on ConnectedToCellular { signalStrengthPercent } } operationParams { mode ledEnabled ledOffAt } } ongoingActivity { __typename lastReportTimestamp areaName ... on OngoingWalk { positions { date errorRadius position { latitude longitude } } } ... on OngoingRest { position { latitude longitude } place { position { latitude longitude } } } } currentActivitySummary(period: DAILY) { totalSteps stepGoal totalDistance } restFeed(cursor: null, period: DAY) { __typename restSummary { __typename sleepSecondsTotal napSecondsTotal } } } bases { baseId name online infoLastUpdated position { latitude longitude } } } } } }`
)

// httpDoer is the SDK HTTP client surface; tests swap in a fake.
type httpDoer interface {
	Do(sdk.HTTPRequest) (*sdk.HTTPResponse, error)
}

type apiError struct {
	code   string
	status int
}

func (e *apiError) Error() string { return e.code }

func errorCode(err error) string {
	var typed *apiError
	if errors.As(err, &typed) {
		return typed.code
	}
	return "tryfi_request_failed"
}

type pollSnapshot struct {
	Households        []householdSnapshot
	SkippedCollarless int
	Warnings          []string
}

type householdSnapshot struct {
	ID, Name   string
	Pets       []petSnapshot
	Bases      []baseSnapshot
	Incomplete bool
}

type petSnapshot struct {
	ID, Name, DeviceID                            string
	BatteryPercent, DailySteps, DailyDistanceM    *float64
	SleepSeconds, NapSeconds, ErrorRadiusM        *float64
	Latitude, Longitude                           float64
	IsCharging                                    *bool
	TemperatureC, SignalStrengthPercent, StepGoal *float64
	ConnectionType, OperationMode, ActivityType   string
	AreaName                                      string
	LEDEffectiveOn, HasLocation                   bool
	LastReportAt                                  time.Time
}

type baseSnapshot struct {
	ID, Name            string
	Online              *bool
	HasPosition         bool
	InfoLastUpdated     time.Time
	Latitude, Longitude float64
}

type tryfiClient struct {
	http         httpDoer
	timeoutMS    int
	cookieHeader string
	now          func() time.Time
}

func newTryFiClient(doer httpDoer, timeoutMS int, now func() time.Time) *tryfiClient {
	if now == nil {
		now = func() time.Time { return time.Now().UTC() }
	}
	return &tryfiClient{http: doer, timeoutMS: timeoutMS, now: now}
}

func (c *tryfiClient) login() error {
	resp, err := c.http.Do(sdk.HTTPRequest{
		Method:       http.MethodPost,
		URL:          tryfiAPIBase + "/auth/login",
		Headers:      map[string]string{"Content-Type": "application/x-www-form-urlencoded", "User-Agent": tryfiUserAgent, "Accept": "application/json"},
		TimeoutMS:    c.timeoutMS,
		ResponseMode: sdk.ResponseModeEnvelope,
	})
	if err != nil || resp == nil {
		return &apiError{code: "tryfi_login_failed"}
	}
	if resp.Status < 200 || resp.Status >= 300 {
		return &apiError{code: "tryfi_login_http_" + strconv.Itoa(resp.Status), status: resp.Status}
	}
	if len(resp.Body) > 0 {
		if errField := gjson.ParseBytes(resp.Body).Get("error"); errField.Exists() && errField.Type != gjson.Null {
			return &apiError{code: "tryfi_login_rejected", status: resp.Status}
		}
	}
	cookie := extractCookieHeader(resp.Header("Set-Cookie"))
	if cookie == "" {
		return &apiError{code: "tryfi_login_no_session_cookie", status: resp.Status}
	}
	c.cookieHeader = cookie
	return nil
}

func (c *tryfiClient) poll() (pollSnapshot, error) {
	if c.cookieHeader == "" {
		if err := c.login(); err != nil {
			return pollSnapshot{}, err
		}
	}
	body, err := json.Marshal(map[string]any{"query": tryfiHouseholdsQuery})
	if err != nil {
		return pollSnapshot{}, &apiError{code: "tryfi_request_marshal_failed"}
	}
	for attempt := 0; attempt < 2; attempt++ {
		resp, doErr := c.http.Do(sdk.HTTPRequest{
			Method:       http.MethodPost,
			URL:          tryfiAPIBase + "/graphql",
			Headers:      map[string]string{"Content-Type": "application/json", "Accept": "application/json", "User-Agent": tryfiUserAgent, "Cookie": c.cookieHeader},
			Body:         body,
			TimeoutMS:    c.timeoutMS,
			ResponseMode: sdk.ResponseModeEnvelope,
		})
		if doErr != nil || resp == nil {
			return pollSnapshot{}, &apiError{code: "tryfi_graphql_failed"}
		}
		if resp.Status == http.StatusUnauthorized || resp.Status == http.StatusForbidden {
			if attempt == 0 {
				c.cookieHeader = ""
				if loginErr := c.login(); loginErr != nil {
					return pollSnapshot{}, loginErr
				}
				continue
			}
			return pollSnapshot{}, &apiError{code: "tryfi_auth_failed", status: resp.Status}
		}
		if resp.Status < 200 || resp.Status >= 300 {
			return pollSnapshot{}, &apiError{code: "tryfi_graphql_http_" + strconv.Itoa(resp.Status), status: resp.Status}
		}
		if !gjson.ValidBytes(resp.Body) {
			return pollSnapshot{}, &apiError{code: "tryfi_graphql_invalid_response", status: resp.Status}
		}
		root := gjson.ParseBytes(resp.Body)
		if !root.IsObject() {
			return pollSnapshot{}, &apiError{code: "tryfi_graphql_invalid_response", status: resp.Status}
		}
		errSummary := classifyGraphQLErrors(root.Get("errors"))
		if errSummary.topAuth {
			if attempt == 0 {
				c.cookieHeader = ""
				if loginErr := c.login(); loginErr != nil {
					return pollSnapshot{}, loginErr
				}
				continue
			}
			return pollSnapshot{}, &apiError{code: "tryfi_auth_failed", status: resp.Status}
		}
		data := root.Get("data")
		user := data.Get("currentUser")
		households := user.Get("userHouseholds")
		if !data.IsObject() || !user.IsObject() || !households.IsArray() {
			if errSummary.topOther || len(errSummary.warnings) > 0 || (root.Get("errors").IsArray() && len(root.Get("errors").Array()) > 0) {
				return pollSnapshot{}, &apiError{code: "tryfi_graphql_error", status: resp.Status}
			}
			return pollSnapshot{}, &apiError{code: "tryfi_graphql_invalid_response", status: resp.Status}
		}
		if errSummary.topOther {
			return pollSnapshot{}, &apiError{code: "tryfi_graphql_error", status: resp.Status}
		}
		snap := decodeHouseholds(households, errSummary, c.now())
		snap.Warnings = append(snap.Warnings, errSummary.warnings...)
		return snap, nil
	}
	return pollSnapshot{}, &apiError{code: "tryfi_auth_failed"}
}

type graphQLErrorSummary struct {
	topAuth           bool
	topOther          bool
	warnings          []string
	incompleteAll     bool
	incompleteIndexes map[int]bool
}

func isGraphQLAuthError(e gjson.Result) bool {
	code := strings.ToUpper(strings.TrimSpace(e.Get("extensions.code").String()))
	switch code {
	case "UNAUTHENTICATED", "UNAUTHORIZED", "FORBIDDEN", "AUTH_FAILED", "AUTHENTICATION_ERROR":
		return true
	}
	msg := strings.ToLower(e.Get("message").String())
	return strings.Contains(msg, "unauthorized") ||
		strings.Contains(msg, "unauthenticated") ||
		strings.Contains(msg, "forbidden") ||
		strings.Contains(msg, "authentication")
}

func classifyGraphQLErrors(errs gjson.Result) graphQLErrorSummary {
	summary := graphQLErrorSummary{}
	for _, e := range errs.Array() {
		path := e.Get("path").Array()
		scoped := false
		hhIdx, hasHHIdx := -1, false
		for i, seg := range path {
			if seg.Type != gjson.String {
				continue
			}
			switch seg.String() {
			case "pets", "bases":
				scoped = true
			case "userHouseholds":
				if i+1 < len(path) && path[i+1].Type == gjson.Number {
					hhIdx, hasHHIdx = int(path[i+1].Int()), true
				}
			}
		}
		if isGraphQLAuthError(e) {
			if scoped {
				summary.warnings = append(summary.warnings, "tryfi_pet_unauthorized_skipped")
				if hasHHIdx {
					if summary.incompleteIndexes == nil {
						summary.incompleteIndexes = map[int]bool{}
					}
					summary.incompleteIndexes[hhIdx] = true
				} else {
					summary.incompleteAll = true
				}
			} else {
				summary.topAuth = true
			}
			continue
		}
		if scoped {
			summary.warnings = append(summary.warnings, "tryfi_graphql_partial_error")
			if hasHHIdx {
				if summary.incompleteIndexes == nil {
					summary.incompleteIndexes = map[int]bool{}
				}
				summary.incompleteIndexes[hhIdx] = true
			} else {
				summary.incompleteAll = true
			}
		} else {
			summary.topOther = true
		}
	}
	return summary
}

func decodeHouseholds(entries gjson.Result, errSummary graphQLErrorSummary, now time.Time) pollSnapshot {
	var snap pollSnapshot
	for idx, entry := range entries.Array() {
		hh := entry.Get("household")
		hhID := strings.TrimSpace(hh.Get("id").String())
		if hhID == "" {
			continue
		}
		out := householdSnapshot{
			ID:         hhID,
			Name:       strings.TrimSpace(hh.Get("name").String()),
			Incomplete: errSummary.incompleteAll || errSummary.incompleteIndexes[idx],
		}
		petsField := hh.Get("pets")
		if !petsField.IsArray() {
			out.Incomplete = true
		} else {
			for _, p := range petsField.Array() {
				if !p.IsObject() {
					out.Incomplete = true
					continue
				}
				petID := strings.TrimSpace(p.Get("id").String())
				if petID == "" {
					out.Incomplete = true
					continue
				}
				dev := p.Get("device")
				if !dev.Exists() || !dev.IsObject() {
					if dev.Type == gjson.Null {
						snap.SkippedCollarless++
					}
					out.Incomplete = true
					continue
				}
				out.Pets = append(out.Pets, decodePet(p, dev, petID, now))
			}
		}
		basesField := hh.Get("bases")
		if !basesField.IsArray() {
			out.Incomplete = true
		} else {
			for _, b := range basesField.Array() {
				if !b.IsObject() {
					continue
				}
				baseID := strings.TrimSpace(b.Get("baseId").String())
				if baseID == "" {
					continue
				}
				bs := baseSnapshot{
					ID:              baseID,
					Name:            strings.TrimSpace(b.Get("name").String()),
					Online:          decodeOptionalBool(b.Get("online")),
					InfoLastUpdated: parseServerTime(b.Get("infoLastUpdated").String()),
				}
				bs.Latitude, bs.Longitude, bs.HasPosition = decodeLatLon(b.Get("position"))
				out.Bases = append(out.Bases, bs)
			}
		}
		snap.Households = append(snap.Households, out)
	}
	return snap
}

func decodePet(p, dev gjson.Result, petID string, now time.Time) petSnapshot {
	ps := petSnapshot{
		ID:             petID,
		Name:           strings.TrimSpace(p.Get("name").String()),
		DeviceID:       strings.TrimSpace(dev.Get("id").String()),
		OperationMode:  strings.TrimSpace(dev.Get("operationParams.mode").String()),
		ConnectionType: strings.TrimSpace(dev.Get("lastConnectionState.__typename").String()),
		DailySteps:     decodeOptionalFloat(p.Get("currentActivitySummary.totalSteps")),
		DailyDistanceM: decodeOptionalFloat(p.Get("currentActivitySummary.totalDistance")),
		StepGoal:       decodeOptionalFloat(p.Get("currentActivitySummary.stepGoal")),
	}
	if info := dev.Get("info"); info.IsObject() {
		ps.BatteryPercent = decodeOptionalFloat(info.Get("batteryPercent"))
		ps.IsCharging = decodeOptionalBool(info.Get("isCharging"))
		if t := decodeOptionalFloat(info.Get("temperature")); t != nil {
			v := *t / 100.0
			ps.TemperatureC = &v
		}
	}
	ps.SignalStrengthPercent = decodeOptionalFloat(dev.Get("lastConnectionState.signalStrengthPercent"))
	if dev.Get("operationParams.ledEnabled").Bool() {
		if offAt := parseServerTime(dev.Get("operationParams.ledOffAt").String()); !offAt.IsZero() && now.Before(offAt) {
			ps.LEDEffectiveOn = true
		}
	}
	if act := p.Get("ongoingActivity"); act.IsObject() {
		ps.ActivityType = strings.TrimSpace(act.Get("__typename").String())
		ps.AreaName = strings.TrimSpace(act.Get("areaName").String())
		ps.LastReportAt = parseServerTime(act.Get("lastReportTimestamp").String())
		if positions := act.Get("positions").Array(); len(positions) > 0 {
			last := positions[len(positions)-1]
			if ps.LastReportAt.IsZero() {
				ps.LastReportAt = parseServerTime(last.Get("date").String())
			}
			if er := decodeOptionalFloat(last.Get("errorRadius")); er != nil && *er >= 0 {
				ps.ErrorRadiusM = er
			}
			ps.Latitude, ps.Longitude, ps.HasLocation = decodeLatLon(last.Get("position"))
		} else if lat, lon, ok := decodeLatLon(act.Get("position")); ok {
			ps.Latitude, ps.Longitude, ps.HasLocation = lat, lon, true
		} else {
			ps.Latitude, ps.Longitude, ps.HasLocation = decodeLatLon(act.Get("place.position"))
		}
	}
	if rest := p.Get("restFeed.restSummary"); rest.IsObject() && rest.Get("__typename").String() != "UnavailableRestSummaryData" {
		ps.SleepSeconds = decodeOptionalFloat(rest.Get("sleepSecondsTotal"))
		ps.NapSeconds = decodeOptionalFloat(rest.Get("napSecondsTotal"))
	}
	return ps
}

func decodeOptionalFloat(v gjson.Result) *float64 {
	if v.Type != gjson.Number {
		return nil
	}
	f := v.Float()
	if math.IsNaN(f) || math.IsInf(f, 0) {
		return nil
	}
	return &f
}

func decodeOptionalBool(v gjson.Result) *bool {
	if v.Type != gjson.True && v.Type != gjson.False {
		return nil
	}
	b := v.Bool()
	return &b
}

func decodeLatLon(pos gjson.Result) (float64, float64, bool) {
	if !pos.IsObject() {
		return 0, 0, false
	}
	lat, lon := pos.Get("latitude"), pos.Get("longitude")
	if lat.Type == gjson.Number && lon.Type == gjson.Number && validCoord(lat.Float(), lon.Float()) {
		return lat.Float(), lon.Float(), true
	}
	return 0, 0, false
}

func parseServerTime(raw string) time.Time {
	raw = strings.TrimSpace(raw)
	if t, err := time.Parse(time.RFC3339Nano, raw); err == nil {
		return t.UTC()
	}
	if t, err := time.Parse(time.RFC3339, raw); err == nil {
		return t.UTC()
	}
	return time.Time{}
}

// extractCookieHeader extracts name=value pairs from a single or comma-joined Set-Cookie value.
func extractCookieHeader(raw string) string {
	var pairs []string
	seen := map[string]int{}
	for _, chunk := range strings.Split(raw, ",") {
		first := strings.TrimSpace(strings.SplitN(strings.TrimSpace(chunk), ";", 2)[0])
		eq := strings.IndexByte(first, '=')
		if eq <= 0 {
			continue
		}
		name, val := strings.TrimSpace(first[:eq]), strings.TrimSpace(first[eq+1:])
		if name == "" || val == "" {
			continue
		}
		switch strings.ToLower(name) {
		case "expires", "max-age", "path", "domain", "samesite", "priority", "secure", "httponly", "partitioned":
			continue
		}
		pair := name + "=" + val
		if idx, ok := seen[name]; ok {
			pairs[idx] = pair
		} else {
			seen[name] = len(pairs)
			pairs = append(pairs, pair)
		}
	}
	return strings.Join(pairs, "; ")
}
