package main

import (
	"crypto/rand"
	"strings"
	"testing"
	"time"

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

	t.Run("skips per-pet GraphQL Unauthorized without re-login", func(t *testing.T) {
		logins, gqlCalls := 0, 0
		doer := &fakeDoer{fn: func(req sdk.HTTPRequest) (*sdk.HTTPResponse, error) {
			if strings.HasSuffix(req.URL, "/auth/login") {
				logins++
				return &sdk.HTTPResponse{Status: 200, Headers: map[string]string{"Set-Cookie": "fi_session=" + rand.Text()}}, nil
			}
			gqlCalls++
			return &sdk.HTTPResponse{Status: 200, Body: []byte(`{"errors":[{"message":"Unauthorized","path":["currentUser","userHouseholds",0,"household","pets",1]}],"data":{"currentUser":{"userHouseholds":[]}}}`)}, nil
		}}
		snap, err := newTryFiClient(doer, 5000, nil).poll()
		if err != nil {
			t.Fatalf("poll: %v", err)
		}
		if logins != 1 || gqlCalls != 1 || len(snap.Warnings) != 1 {
			t.Fatalf("logins=%d gqlCalls=%d warnings=%v, want 1/1/[1 warning]", logins, gqlCalls, snap.Warnings)
		}
	})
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
                  "moduleId": "mod-1",
                  "buildId": "b1",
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
                  "info": {"batteryPercent": 45},
                  "lastConnectionState": {"__typename": "ConnectedToUser", "user": {"id": "u1", "firstName": null, "lastName": null}},
                  "operationParams": {"mode": "NORMAL", "ledEnabled": true, "ledOffAt": "2026-11-01T11:00:00Z"}
                },
                "ongoingActivity": {"__typename": "OngoingRest", "position": null, "place": {"position": {"latitude": 37.7751, "longitude": -122.4192}}},
                "restFeed": {"__typename": "RestFeed", "restSummary": {"__typename": "UnavailableRestSummaryData"}}
              }
            ],
            "bases": [
              {"id": "base-1", "name": "Kitchen", "online": true, "infoLastUpdated": "2026-11-01T11:58:00Z", "position": null},
              {"id": "base-2", "name": "Porch", "online": false, "infoLastUpdated": "2026-11-01T11:50:00Z", "position": {"latitude": 37.7749, "longitude": -122.4194}}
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
	if snap.SkippedCollarless != 1 || len(snap.Households) != 1 || len(snap.Households[0].Pets) != 2 {
		t.Fatalf("unexpected snapshot counts: skipped=%d households=%d", snap.SkippedCollarless, len(snap.Households))
	}
	scout := snap.Households[0].Pets[0]
	if scout.TemperatureC == nil || *scout.TemperatureC != 21.5 {
		t.Fatalf("TemperatureC = %v, want 21.5", scout.TemperatureC)
	}
	if !scout.LEDEffectiveOn || scout.SignalStrengthPercent == nil || *scout.SignalStrengthPercent != 74 {
		t.Fatalf("unexpected scout device fields: %+v", scout)
	}
	wantReport := time.Date(2026, 11, 1, 11, 55, 0, 0, time.UTC)
	if !scout.LastReportAt.Equal(wantReport) {
		t.Fatalf("LastReportAt = %v, want %v", scout.LastReportAt, wantReport)
	}
	luna := snap.Households[0].Pets[1]
	if luna.LEDEffectiveOn || !luna.HasLocation || luna.Latitude != 37.7751 || luna.SleepSeconds != 0 {
		t.Fatalf("unexpected luna fallback fields: %+v", luna)
	}
	if snap.Households[0].Bases[0].HasPosition || !snap.Households[0].Bases[1].HasPosition {
		t.Fatalf("unexpected base positions: %+v", snap.Households[0].Bases)
	}
}

func TestGraphQLQueryOmitsDeprecatedFields(t *testing.T) {
	for _, want := range []string{"userHouseholds", "homeLocation", "ongoingActivity", "currentActivitySummary(period: DAILY)", "restFeed(cursor: null, period: DAY)"} {
		if !strings.Contains(tryfiHouseholdsQuery, want) {
			t.Fatalf("query missing %q", want)
		}
	}
	for _, removed := range []string{"homeCityState", "walksVersion", "batteryHealth", "restSummaryFeed"} {
		if strings.Contains(tryfiHouseholdsQuery, removed) {
			t.Fatalf("query contains removed field %q", removed)
		}
	}
}
