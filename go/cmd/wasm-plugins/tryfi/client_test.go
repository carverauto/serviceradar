package main

import (
	"crypto/rand"
	"encoding/json"
	"fmt"
	"strings"
	"testing"
	"time"
	"unicode"

	"github.com/carverauto/serviceradar-sdk-go/v2/sdk"
)

type fakeDoer struct {
	fn       func(sdk.HTTPRequest) (*sdk.HTTPResponse, error)
	requests []sdk.HTTPRequest
}

func (f *fakeDoer) Do(req sdk.HTTPRequest) (*sdk.HTTPResponse, error) {
	f.requests = append(f.requests, req)
	return f.fn(req)
}

func TestLoginAndCookieExtraction(t *testing.T) {
	sid := rand.Text()
	prefs := rand.Text()
	doer := &fakeDoer{}
	doer.fn = func(req sdk.HTTPRequest) (*sdk.HTTPResponse, error) {
		if req.URL == tryfiAPIBase+"/auth/login" {
			return &sdk.HTTPResponse{
				Status: 200,
				Headers: map[string]string{
					"Set-Cookie": "fi_session=" + sid + "; Expires=Wed, 21 Oct 2026 07:28:00 GMT; Path=/; Secure; HttpOnly,prefs=" + prefs + "; Path=/; SameSite=Lax",
				},
				Body: []byte(`{"userId":"user-1"}`),
			}, nil
		}
		return &sdk.HTTPResponse{Status: 200, Body: []byte(`{"data":{"currentUser":{"userHouseholds":[]}}}`)}, nil
	}

	client := newTryFiClient(doer, 15000, func() time.Time { return time.Date(2026, 11, 1, 12, 0, 0, 0, time.UTC) })
	if _, err := client.poll(); err != nil {
		t.Fatalf("poll: %v", err)
	}
	if len(doer.requests) != 2 {
		t.Fatalf("requests = %d, want 2", len(doer.requests))
	}
	loginReq := doer.requests[0]
	if loginReq.Method != "POST" || loginReq.ResponseMode != sdk.ResponseModeEnvelope || len(loginReq.Body) != 0 {
		t.Fatalf("unexpected login request: method=%s mode=%s bodyLen=%d", loginReq.Method, loginReq.ResponseMode, len(loginReq.Body))
	}
	if loginReq.Headers["Content-Type"] != "application/x-www-form-urlencoded" || loginReq.Headers["User-Agent"] != tryfiUserAgent {
		t.Fatalf("unexpected login headers: %v", loginReq.Headers)
	}
	gqlReq := doer.requests[1]
	wantCookie := "fi_session=" + sid + "; prefs=" + prefs
	if gqlReq.Headers["Cookie"] != wantCookie {
		t.Fatalf("graphql Cookie mismatch (got len %d, want len %d)", len(gqlReq.Headers["Cookie"]), len(wantCookie))
	}
}

func TestLoginRejectsHTTPErrorAndJSONError(t *testing.T) {
	secret := rand.Text()
	cases := []struct {
		name string
		resp *sdk.HTTPResponse
		want string
	}{
		{name: "http 500", resp: &sdk.HTTPResponse{Status: 500, Body: []byte(secret)}, want: "tryfi_login_http_500"},
		{name: "http 200 json error", resp: &sdk.HTTPResponse{Status: 200, Body: []byte(`{"error":{"message":"` + secret + `"}}`)}, want: "tryfi_login_rejected"},
		{name: "missing set-cookie", resp: &sdk.HTTPResponse{Status: 200, Body: []byte(`{"ok":true}`)}, want: "tryfi_login_no_session_cookie"},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			doer := &fakeDoer{fn: func(sdk.HTTPRequest) (*sdk.HTTPResponse, error) { return tc.resp, nil }}
			_, err := newTryFiClient(doer, 5000, nil).poll()
			if err == nil || err.Error() != tc.want {
				t.Fatalf("err = %v, want %s", err, tc.want)
			}
			if strings.Contains(err.Error(), secret) {
				t.Fatal("error leaked response content")
			}
		})
	}
}

func TestPollReauthenticatesOnceOnAuthExpiry(t *testing.T) {
	t.Run("recovers on HTTP 401", func(t *testing.T) {
		logins, gqlCalls := 0, 0
		doer := &fakeDoer{fn: func(req sdk.HTTPRequest) (*sdk.HTTPResponse, error) {
			if strings.HasSuffix(req.URL, "/auth/login") {
				logins++
				return &sdk.HTTPResponse{Status: 200, Headers: map[string]string{"Set-Cookie": "fi_session=" + rand.Text()}}, nil
			}
			gqlCalls++
			if gqlCalls == 1 {
				return &sdk.HTTPResponse{Status: 401}, nil
			}
			return &sdk.HTTPResponse{Status: 200, Body: []byte(`{"data":{"currentUser":{"userHouseholds":[]}}}`)}, nil
		}}
		if _, err := newTryFiClient(doer, 5000, nil).poll(); err != nil {
			t.Fatalf("poll: %v", err)
		}
		if logins != 2 || gqlCalls != 2 {
			t.Fatalf("logins=%d gqlCalls=%d, want 2/2", logins, gqlCalls)
		}
	})

	t.Run("stops after single retry on persistent top-level GraphQL Unauthorized", func(t *testing.T) {
		logins, gqlCalls := 0, 0
		doer := &fakeDoer{fn: func(req sdk.HTTPRequest) (*sdk.HTTPResponse, error) {
			if strings.HasSuffix(req.URL, "/auth/login") {
				logins++
				return &sdk.HTTPResponse{Status: 200, Headers: map[string]string{"Set-Cookie": "fi_session=" + rand.Text()}}, nil
			}
			gqlCalls++
			return &sdk.HTTPResponse{Status: 200, Body: []byte(`{"errors":[{"message":"Unauthorized","path":["currentUser"]}]}`)}, nil
		}}
		_, err := newTryFiClient(doer, 5000, nil).poll()
		if err == nil || err.Error() != "tryfi_auth_failed" {
			t.Fatalf("err = %v, want tryfi_auth_failed", err)
		}
		if logins != 2 || gqlCalls != 2 {
			t.Fatalf("logins=%d gqlCalls=%d, want 2/2", logins, gqlCalls)
		}
	})

	t.Run("reauthenticates once on extensions.code UNAUTHENTICATED without message substring", func(t *testing.T) {
		logins, gqlCalls := 0, 0
		doer := &fakeDoer{fn: func(req sdk.HTTPRequest) (*sdk.HTTPResponse, error) {
			if strings.HasSuffix(req.URL, "/auth/login") {
				logins++
				return &sdk.HTTPResponse{Status: 200, Headers: map[string]string{"Set-Cookie": "fi_session=" + rand.Text()}}, nil
			}
			gqlCalls++
			if gqlCalls == 1 {
				return &sdk.HTTPResponse{Status: 200, Body: []byte(`{"errors":[{"message":"session expired","extensions":{"code":"UNAUTHENTICATED"}}]}`)}, nil
			}
			return &sdk.HTTPResponse{Status: 200, Body: []byte(`{"data":{"currentUser":{"userHouseholds":[]}}}`)}, nil
		}}
		if _, err := newTryFiClient(doer, 5000, nil).poll(); err != nil {
			t.Fatalf("poll: %v", err)
		}
		if logins != 2 || gqlCalls != 2 {
			t.Fatalf("logins=%d gqlCalls=%d, want 2/2", logins, gqlCalls)
		}
	})

	t.Run("skips per-pet GraphQL Unauthorized without re-login and marks household incomplete", func(t *testing.T) {
		logins, gqlCalls := 0, 0
		doer := &fakeDoer{fn: func(req sdk.HTTPRequest) (*sdk.HTTPResponse, error) {
			if strings.HasSuffix(req.URL, "/auth/login") {
				logins++
				return &sdk.HTTPResponse{Status: 200, Headers: map[string]string{"Set-Cookie": "fi_session=" + rand.Text()}}, nil
			}
			gqlCalls++
			return &sdk.HTTPResponse{Status: 200, Body: []byte(`{"errors":[{"message":"Unauthorized","path":["currentUser","userHouseholds",0,"household","pets",1]}],"data":{"currentUser":{"userHouseholds":[{"household":{"id":"hh-1","name":"Home","pets":[],"bases":[]}}]}}}`)}, nil
		}}
		snap, err := newTryFiClient(doer, 5000, nil).poll()
		if err != nil {
			t.Fatalf("poll: %v", err)
		}
		if logins != 1 || gqlCalls != 1 || len(snap.Warnings) != 1 || len(snap.Households) != 1 || !snap.Households[0].Incomplete {
			t.Fatalf("logins=%d gqlCalls=%d warnings=%v households=%+v", logins, gqlCalls, snap.Warnings, snap.Households)
		}
	})
}

func TestPollValidatesGraphQLResponseAndPropagatesErrors(t *testing.T) {
	secret := rand.Text()
	cases := []struct {
		name string
		body string
		want string
	}{
		{
			name: "validation error without data fails",
			body: `{"errors":[{"message":"Cannot query field ` + secret + ` on type Device"}]}`,
			want: "tryfi_graphql_error",
		},
		{
			name: "null currentUser with error fails",
			body: `{"data":{"currentUser":null},"errors":[{"message":"internal ` + secret + `"}]}`,
			want: "tryfi_graphql_error",
		},
		{
			name: "missing userHouseholds without errors fails",
			body: `{"data":{"currentUser":{}}}`,
			want: "tryfi_graphql_invalid_response",
		},
		{
			name: "null userHouseholds fails",
			body: `{"data":{"currentUser":{"userHouseholds":null}}}`,
			want: "tryfi_graphql_invalid_response",
		},
		{
			name: "truncated invalid json fails",
			body: `{"data":{"currentUser":`,
			want: "tryfi_graphql_invalid_response",
		},
		{
			name: "top-level non-auth error with empty array fails",
			body: `{"errors":[{"message":"rate limited ` + secret + `"}],"data":{"currentUser":{"userHouseholds":[]}}}`,
			want: "tryfi_graphql_error",
		},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			doer := &fakeDoer{fn: func(req sdk.HTTPRequest) (*sdk.HTTPResponse, error) {
				if strings.HasSuffix(req.URL, "/auth/login") {
					return &sdk.HTTPResponse{Status: 200, Headers: map[string]string{"Set-Cookie": "fi_session=" + rand.Text()}}, nil
				}
				return &sdk.HTTPResponse{Status: 200, Body: []byte(tc.body)}, nil
			}}
			_, err := newTryFiClient(doer, 5000, nil).poll()
			if err == nil || err.Error() != tc.want {
				t.Fatalf("err = %v, want %s", err, tc.want)
			}
			if strings.Contains(err.Error(), secret) {
				t.Fatal("error leaked upstream GraphQL message")
			}
		})
	}
}

func TestPollDecodesNullSafeModernSchema(t *testing.T) {
	now := time.Date(2026, 11, 1, 12, 0, 0, 0, time.UTC)
	fixture := `{
  "data": {
    "currentUser": {
      "userHouseholds": [
        {
          "household": {
            "id": "hh-1",
            "name": "Example Home",
            "pets": [
              {
                "id": "pet-1",
                "name": "Scout",
                "homeLocation": {"city": "San Francisco", "state": "CA", "cityState": "San Francisco, CA"},
                "device": {
                  "id": "dev-1",
                  "info": {"batteryPercent": 82, "isCharging": false, "temperature": 2150},
                  "lastConnectionState": {"__typename": "ConnectedToCellular", "signalStrengthPercent": 74},
                  "operationParams": {"mode": "NORMAL", "ledEnabled": true, "ledOffAt": "2026-11-01T12:15:00Z"}
                },
                "ongoingActivity": {
                  "__typename": "OngoingWalk",
                  "lastReportTimestamp": "2026-11-01T11:55:00Z",
                  "areaName": "Neighborhood",
                  "positions": [
                    {"date": "2026-11-01T11:54:00Z", "errorRadius": 12, "position": {"latitude": 37.7740, "longitude": -122.4190}},
                    {"date": "2026-11-01T11:55:00Z", "errorRadius": 8, "position": {"latitude": 37.7749, "longitude": -122.4194}}
                  ]
                },
                "currentActivitySummary": {"totalSteps": 4200, "stepGoal": 10000, "totalDistance": 2100.5},
                "restFeed": {"__typename": "RestFeed", "restSummary": {"__typename": "RestSummaryData", "sleepSecondsTotal": 28800, "napSecondsTotal": 3600}}
              },
              {
                "id": "pet-collarless",
                "name": "Buddy",
                "device": null
              },
              {
                "id": "pet-rest",
                "name": "Luna",
                "device": {
                  "id": "dev-2",
                  "info": null,
                  "lastConnectionState": {"__typename": "ConnectedToUser"},
                  "operationParams": {"ledEnabled": true, "ledOffAt": "2026-11-01T11:00:00Z"}
                },
                "ongoingActivity": {"__typename": "OngoingRest", "position": null, "place": {"position": {"latitude": 37.7751, "longitude": -122.4192}}},
                "restFeed": {"__typename": "RestFeed", "restSummary": {"__typename": "UnavailableRestSummaryData"}}
              }
            ],
            "bases": [
              {"baseId": "base-1", "name": "Kitchen", "online": true, "infoLastUpdated": "2026-11-01T11:58:00Z", "position": null},
              {"baseId": "base-2", "name": "Porch", "online": null, "infoLastUpdated": "2026-11-01T11:50:00Z", "position": {"latitude": 37.7749, "longitude": -122.4194}}
            ]
          }
        }
      ]
    }
  }
}`
	doer := &fakeDoer{fn: func(req sdk.HTTPRequest) (*sdk.HTTPResponse, error) {
		if strings.HasSuffix(req.URL, "/auth/login") {
			return &sdk.HTTPResponse{Status: 200, Headers: map[string]string{"Set-Cookie": "fi_session=" + rand.Text()}}, nil
		}
		return &sdk.HTTPResponse{Status: 200, Body: []byte(fixture)}, nil
	}}
	snap, err := newTryFiClient(doer, 5000, func() time.Time { return now }).poll()
	if err != nil {
		t.Fatalf("poll: %v", err)
	}
	if snap.SkippedCollarless != 1 || len(snap.Households) != 1 || len(snap.Households[0].Pets) != 2 || !snap.Households[0].Incomplete {
		t.Fatalf("unexpected snapshot counts: skipped=%d households=%+v", snap.SkippedCollarless, snap.Households)
	}
	scout := snap.Households[0].Pets[0]
	if scout.BatteryPercent == nil || *scout.BatteryPercent != 82 {
		t.Fatalf("BatteryPercent = %v, want 82", scout.BatteryPercent)
	}
	if scout.TemperatureC == nil || *scout.TemperatureC != 21.5 {
		t.Fatalf("TemperatureC = %v, want 21.5", scout.TemperatureC)
	}
	if !scout.LEDEffectiveOn || scout.SignalStrengthPercent == nil || *scout.SignalStrengthPercent != 74 {
		t.Fatalf("unexpected scout device fields: %+v", scout)
	}
	if scout.ErrorRadiusM == nil || *scout.ErrorRadiusM != 8 || scout.SleepSeconds == nil || *scout.SleepSeconds != 28800 || scout.NapSeconds == nil || *scout.NapSeconds != 3600 {
		t.Fatalf("unexpected scout optional metrics: %+v", scout)
	}
	wantReport := time.Date(2026, 11, 1, 11, 55, 0, 0, time.UTC)
	if !scout.LastReportAt.Equal(wantReport) {
		t.Fatalf("LastReportAt = %v, want %v", scout.LastReportAt, wantReport)
	}
	luna := snap.Households[0].Pets[1]
	if luna.LEDEffectiveOn || !luna.HasLocation || luna.Latitude != 37.7751 {
		t.Fatalf("unexpected luna fallback fields: %+v", luna)
	}
	if luna.BatteryPercent != nil || luna.OperationMode != "" || luna.DailySteps != nil || luna.DailyDistanceM != nil || luna.ErrorRadiusM != nil || luna.SleepSeconds != nil || luna.NapSeconds != nil {
		t.Fatalf("expected missing measurements to stay nil/empty on luna: %+v", luna)
	}
	if snap.Households[0].Bases[0].ID != "base-1" || snap.Households[0].Bases[0].Online == nil || !*snap.Households[0].Bases[0].Online || snap.Households[0].Bases[0].HasPosition {
		t.Fatalf("unexpected base-1: %+v", snap.Households[0].Bases[0])
	}
	if snap.Households[0].Bases[1].ID != "base-2" || snap.Households[0].Bases[1].Online != nil || !snap.Households[0].Bases[1].HasPosition {
		t.Fatalf("unexpected base-2: %+v", snap.Households[0].Bases[1])
	}
}

type gqlFieldSpec struct {
	targetType   string // empty means scalar leaf
	requiredArgs map[string]string
}

var supportedTryFiSchema = map[string]map[string]gqlFieldSpec{
	"Query":               {"currentUser": {targetType: "User"}},
	"User":                {"userHouseholds": {targetType: "UserHousehold"}},
	"UserHousehold":       {"household": {targetType: "Household"}},
	"Household":           {"id": {}, "name": {}, "pets": {targetType: "Pet"}, "bases": {targetType: "ChargingBase"}},
	"Pet":                 {"id": {}, "name": {}, "homeLocation": {targetType: "HomeLocation"}, "device": {targetType: "Device"}, "ongoingActivity": {targetType: "OngoingActivity"}, "currentActivitySummary": {targetType: "ActivitySummary", requiredArgs: map[string]string{"period": "DAILY"}}, "restFeed": {targetType: "RestFeed", requiredArgs: map[string]string{"cursor": "null", "period": "DAY"}}},
	"HomeLocation":        {"city": {}, "state": {}, "cityState": {}},
	"Device":              {"id": {}, "info": {}, "lastConnectionState": {targetType: "ConnectionState"}, "operationParams": {targetType: "OperationParams"}},
	"ConnectionState":     {"__typename": {}},
	"ConnectedToCellular": {"__typename": {}, "signalStrengthPercent": {}},
	"OperationParams":     {"mode": {}, "ledEnabled": {}, "ledOffAt": {}},
	"OngoingActivity":     {"__typename": {}, "lastReportTimestamp": {}, "areaName": {}},
	"OngoingWalk":         {"positions": {targetType: "Location"}},
	"OngoingRest":         {"position": {targetType: "Position"}, "place": {targetType: "Place"}},
	"Location":            {"date": {}, "errorRadius": {}, "position": {targetType: "Position"}},
	"Place":               {"position": {targetType: "Position"}},
	"Position":            {"latitude": {}, "longitude": {}},
	"ActivitySummary":     {"totalSteps": {}, "stepGoal": {}, "totalDistance": {}},
	"RestFeed":            {"__typename": {}, "restSummary": {targetType: "RestSummary"}},
	"RestSummary":         {"__typename": {}, "sleepSecondsTotal": {}, "napSecondsTotal": {}},
	"ChargingBase":        {"baseId": {}, "name": {}, "online": {}, "infoLastUpdated": {}, "position": {targetType: "Position"}},
}

var supportedInlineFragments = map[string]map[string]bool{
	"ConnectionState": {"ConnectedToCellular": true},
	"OngoingActivity": {"OngoingWalk": true, "OngoingRest": true},
}

func validateGraphQLDocument(doc string) error {
	tokens := tokenizeGraphQL(doc)
	pos := 0
	peek := func() string {
		if pos >= len(tokens) {
			return ""
		}
		return tokens[pos]
	}
	next := func() string {
		tok := peek()
		if pos < len(tokens) {
			pos++
		}
		return tok
	}
	if peek() == "query" {
		next()
		if peek() != "{" && peek() != "" {
			next()
		}
	}
	var parseSelectionSet func(typeName string) error
	parseSelectionSet = func(typeName string) error {
		if next() != "{" {
			return fmt.Errorf("expected '{' for %s", typeName)
		}
		fields, ok := supportedTryFiSchema[typeName]
		if !ok {
			return fmt.Errorf("unknown schema type %s", typeName)
		}
		count := 0
		for peek() != "}" && peek() != "" {
			count++
			if peek() == "..." {
				next()
				if next() != "on" {
					return fmt.Errorf("only inline fragments supported on %s", typeName)
				}
				fragType := next()
				if !supportedInlineFragments[typeName][fragType] {
					return fmt.Errorf("unsupported inline fragment %s on %s", fragType, typeName)
				}
				if err := parseSelectionSet(fragType); err != nil {
					return err
				}
				continue
			}
			fieldName := next()
			spec, exists := fields[fieldName]
			if !exists {
				return fmt.Errorf("unsupported field %s.%s", typeName, fieldName)
			}
			gotArgs := map[string]string{}
			if peek() == "(" {
				next()
				for peek() != ")" && peek() != "" {
					k := next()
					if next() != ":" {
						return fmt.Errorf("expected ':' in arguments for %s.%s", typeName, fieldName)
					}
					v := next()
					gotArgs[k] = v
				}
				if next() != ")" {
					return fmt.Errorf("unclosed arguments on %s.%s", typeName, fieldName)
				}
			}
			for reqK, reqV := range spec.requiredArgs {
				if gotArgs[reqK] != reqV {
					return fmt.Errorf("missing or invalid argument %s=%s on %s.%s (got %q)", reqK, reqV, typeName, fieldName, gotArgs[reqK])
				}
			}
			if spec.targetType == "" {
				if peek() == "{" {
					return fmt.Errorf("scalar field %s.%s cannot have subfields", typeName, fieldName)
				}
			} else {
				if peek() != "{" {
					return fmt.Errorf("object field %s.%s requires subfield selection", typeName, fieldName)
				}
				if err := parseSelectionSet(spec.targetType); err != nil {
					return err
				}
			}
		}
		if next() != "}" || count == 0 {
			return fmt.Errorf("empty or unclosed selection set for %s", typeName)
		}
		return nil
	}
	if err := parseSelectionSet("Query"); err != nil {
		return err
	}
	if pos != len(tokens) {
		return fmt.Errorf("unexpected trailing token %q", tokens[pos])
	}
	return nil
}

func tokenizeGraphQL(src string) []string {
	var tokens []string
	for i := 0; i < len(src); {
		r := rune(src[i])
		if unicode.IsSpace(r) || r == ',' {
			i++
			continue
		}
		if strings.HasPrefix(src[i:], "...") {
			tokens = append(tokens, "...")
			i += 3
			continue
		}
		if strings.ContainsRune("{}():", r) {
			tokens = append(tokens, string(r))
			i++
			continue
		}
		j := i
		for j < len(src) && (unicode.IsLetter(rune(src[j])) || unicode.IsDigit(rune(src[j])) || src[j] == '_') {
			j++
		}
		if j == i {
			tokens = append(tokens, string(src[i]))
			i++
			continue
		}
		tokens = append(tokens, src[i:j])
		i = j
	}
	return tokens
}

func TestPollSendsSupportedMinimalGraphQLContract(t *testing.T) {
	var sentQuery string
	doer := &fakeDoer{fn: func(req sdk.HTTPRequest) (*sdk.HTTPResponse, error) {
		if strings.HasSuffix(req.URL, "/auth/login") {
			return &sdk.HTTPResponse{Status: 200, Headers: map[string]string{"Set-Cookie": "fi_session=" + rand.Text()}}, nil
		}
		var body struct {
			Query string `json:"query"`
		}
		if err := json.Unmarshal(req.Body, &body); err != nil {
			t.Fatalf("unmarshal graphql request: %v", err)
		}
		sentQuery = body.Query
		return &sdk.HTTPResponse{Status: 200, Body: []byte(`{"data":{"currentUser":{"userHouseholds":[]}}}`)}, nil
	}}
	if _, err := newTryFiClient(doer, 5000, nil).poll(); err != nil {
		t.Fatalf("poll: %v", err)
	}
	if err := validateGraphQLDocument(sentQuery); err != nil {
		t.Fatalf("outgoing GraphQL query violates contract: %v\nquery=%s", err, sentQuery)
	}

	invalidQueries := []struct {
		name  string
		query string
	}{
		{"scalar info with subfields", `query { currentUser { userHouseholds { household { id pets { id device { id info { batteryPercent } } } } } } }`},
		{"charging base uses id instead of baseId", `query { currentUser { userHouseholds { household { id bases { id name } } } } }`},
		{"removed field homeCityState", `query { currentUser { userHouseholds { household { id pets { id homeCityState } } } } }`},
		{"missing period argument on currentActivitySummary", `query { currentUser { userHouseholds { household { id pets { id currentActivitySummary { totalSteps } } } } } }`},
		{"unused user PII selection", `query { currentUser { userHouseholds { household { id pets { id device { id lastConnectionState { __typename ... on ConnectedToUser { user { firstName } } } } } } } } }`},
	}
	for _, tc := range invalidQueries {
		if err := validateGraphQLDocument(tc.query); err == nil {
			t.Fatalf("validator accepted invalid query %q", tc.name)
		}
	}
}
