package main

import (
	"context"
	"crypto/md5"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"net/http"
	"net/url"
	"regexp"
	"strings"
	"sync"
	"testing"

	"github.com/carverauto/serviceradar-sdk-go/v2/sdk"
)

// Every fixture value below is synthetic and invented for tests.
const (
	fakeDigestRealm    = "AXIS_INVENTED0001"
	fakeDigestNonce    = "invented-nonce-0001"
	fakeDigestOpaque   = "invented-opaque-01"
	fakeDigestUser     = "invented-operator"
	fakeDigestPassword = "invented-pass-!99"
)

type syntheticAxisOS11Camera struct {
	mu                     sync.Mutex
	algorithm              string
	requireDigest          bool
	allowAllProperties     bool
	customProfiles         []map[string]string
	requests               []string
	digestAuthorizedCount  int
	wwwAuthenticateOffered int
	basicAuthorizations    int
	deviceInfoMethods      []string
	invalidVAPIXRequests   []string
}

// vapixMethod checks a JSON-RPC body against the AXIS VAPIX contract for path:
// apiVersion "1.x", one of the documented methods, and for streamprofile.cgi
// list a params.streamProfileName array. It returns the decoded method when
// the body is valid.
func (c *syntheticAxisOS11Camera) vapixMethod(path string, body []byte) (string, bool) {
	var req struct {
		APIVersion string `json:"apiVersion"`
		Method     string `json:"method"`
		Params     *struct {
			StreamProfileName *[]string `json:"streamProfileName"`
		} `json:"params"`
	}
	valid := json.Unmarshal(body, &req) == nil && strings.HasPrefix(req.APIVersion, "1.")
	if valid {
		switch path {
		case axisBasicDeviceInfoPath:
			valid = req.Method == "getAllProperties" || req.Method == "getAllUnrestrictedProperties"
		case axisAPIDiscoveryPath:
			valid = req.Method == "getApiList"
		case axisStreamProfilePath:
			valid = req.Method == "list" && req.Params != nil && req.Params.StreamProfileName != nil
		}
	}
	if !valid {
		c.mu.Lock()
		c.invalidVAPIXRequests = append(c.invalidVAPIXRequests, path+" "+string(body))
		c.mu.Unlock()
		return "", false
	}
	return req.Method, true
}

var vapixInvalidRequestResponse = &sdk.HTTPResponse{
	Status: http.StatusOK,
	Body:   []byte(`{"apiVersion":"1.0","error":{"code":4002,"message":"invented invalid request"}}`),
}

var digestNonceCountPattern = regexp.MustCompile(`^[0-9a-f]{8}$`)

func (c *syntheticAxisOS11Camera) verifyDigest(method, uri, authHeader string) bool {
	if !strings.HasPrefix(authHeader, "Digest ") {
		return false
	}
	params := parseSingleDigestParams(strings.TrimPrefix(authHeader, "Digest "))
	var rawParams map[string]string
	rawParams = extractAllDigestFields(strings.TrimPrefix(authHeader, "Digest "))

	if rawParams["username"] != fakeDigestUser || params.realm != fakeDigestRealm || params.nonce != fakeDigestNonce {
		return false
	}
	if rawParams["uri"] != uri || rawParams["qop"] != "auth" || rawParams["cnonce"] == "" {
		return false
	}
	if !digestNonceCountPattern.MatchString(rawParams["nc"]) {
		return false
	}
	hasher := func(s string) string {
		if strings.EqualFold(c.algorithm, "SHA-256") {
			sum := sha256.Sum256([]byte(s))
			return hex.EncodeToString(sum[:])
		}
		sum := md5.Sum([]byte(s))
		return hex.EncodeToString(sum[:])
	}
	ha1 := hasher(fakeDigestUser + ":" + fakeDigestRealm + ":" + fakeDigestPassword)
	ha2 := hasher(strings.ToUpper(method) + ":" + uri)
	expected := hasher(ha1 + ":" + fakeDigestNonce + ":" + rawParams["nc"] + ":" + rawParams["cnonce"] + ":auth:" + ha2)
	return rawParams["response"] == expected
}

func extractAllDigestFields(raw string) map[string]string {
	out := map[string]string{}
	i := 0
	for i < len(raw) {
		for i < len(raw) && (raw[i] == ' ' || raw[i] == '\t' || raw[i] == ',') {
			i++
		}
		if i >= len(raw) {
			break
		}
		kStart := i
		for i < len(raw) && raw[i] != '=' && raw[i] != ',' {
			i++
		}
		key := strings.ToLower(strings.TrimSpace(raw[kStart:i]))
		if i >= len(raw) || raw[i] != '=' {
			continue
		}
		i++
		for i < len(raw) && (raw[i] == ' ' || raw[i] == '\t') {
			i++
		}
		var val string
		if i < len(raw) && raw[i] == '"' {
			i++
			vStart := i
			for i < len(raw) && raw[i] != '"' {
				i++
			}
			val = raw[vStart:i]
			if i < len(raw) {
				i++
			}
		} else {
			vStart := i
			for i < len(raw) && raw[i] != ',' {
				i++
			}
			val = strings.TrimSpace(raw[vStart:i])
		}
		out[key] = val
	}
	return out
}

func (c *syntheticAxisOS11Camera) handle(_ context.Context, req sdk.HTTPRequest) (*sdk.HTTPResponse, error) {
	parsed, err := url.Parse(req.URL)
	if err != nil {
		return nil, err
	}
	uri := parsed.RequestURI()
	method := strings.ToUpper(req.Method)

	c.mu.Lock()
	c.requests = append(c.requests, method+" "+uri)
	c.mu.Unlock()

	if strings.HasPrefix(req.Headers["Authorization"], "Basic ") {
		c.mu.Lock()
		c.basicAuthorizations++
		c.mu.Unlock()
	}

	if c.requireDigest {
		auth := req.Headers["Authorization"]
		if !c.verifyDigest(method, uri, auth) {
			c.mu.Lock()
			c.wwwAuthenticateOffered++
			c.mu.Unlock()
			alg := c.algorithm
			if alg == "" {
				alg = "MD5"
			}
			return &sdk.HTTPResponse{
				Status: http.StatusUnauthorized,
				Headers: map[string]string{
					"Www-Authenticate": `Digest realm="` + fakeDigestRealm + `", nonce="` + fakeDigestNonce + `", algorithm=` + alg + `, qop="auth", opaque="` + fakeDigestOpaque + `"`,
				},
			}, nil
		}
		c.mu.Lock()
		c.digestAuthorizedCount++
		c.mu.Unlock()
	}

	if method == http.MethodPost {
		vapixMethod, ok := c.vapixMethod(parsed.Path, req.Body)
		if !ok {
			return vapixInvalidRequestResponse, nil
		}
		if parsed.Path == axisBasicDeviceInfoPath {
			c.mu.Lock()
			c.deviceInfoMethods = append(c.deviceInfoMethods, vapixMethod)
			c.mu.Unlock()
			if vapixMethod == "getAllProperties" && !c.allowAllProperties {
				return &sdk.HTTPResponse{Status: http.StatusUnauthorized}, nil
			}
		}
	}

	switch {
	case method == http.MethodPost && parsed.Path == axisBasicDeviceInfoPath:
		return &sdk.HTTPResponse{
			Status: http.StatusOK,
			Body: []byte(`{
				"apiVersion":"1.3",
				"data":{
					"propertyList":{
						"Brand":"AXIS",
						"ProdNbr":"Q1999-TEST",
						"ProdFullName":"AXIS Q1999-TEST Synthetic Thermal Camera",
						"ProdShortName":"AXIS Q1999-TEST",
						"Version":"11.99.0",
						"SerialNumber":"INVENTEDSN001",
						"HardwareID":"999.1"
					}
				}
			}`),
		}, nil

	case method == http.MethodGet && uri == axisParamDeviceInfoPath:
		return &sdk.HTTPResponse{
			Status: http.StatusOK,
			Body: []byte(strings.Join([]string{
				"root.Brand.ProdNbr=Q1999-TEST",
				"root.Properties.System.SerialNumber=INVENTEDSN001",
				"root.Properties.System.Soc=Axis Artpec-9",
				"root.Properties.System.Architecture=aarch64",
				"root.Network.eth0.MACAddress=02:00:5E:10:00:01",
				"root.Network.eth0.IPAddress=192.0.2.20",
			}, "\n")),
		}, nil

	case method == http.MethodPost && parsed.Path == axisAPIDiscoveryPath:
		return &sdk.HTTPResponse{
			Status: http.StatusOK,
			Body: []byte(`{
				"apiVersion":"1.1",
				"method":"getApiList",
				"data":{
					"apiList":[
						{"id":"basic-device-info","version":"1.3"},
						{"id":"stream-profiles","version":"1.0"},
						{"id":"event-streaming-over-websocket","version":"1.0"}
					]
				}
			}`),
		}, nil

	case method == http.MethodPost && parsed.Path == axisStreamProfilePath:
		profiles := c.customProfiles
		if profiles == nil {
			profiles = []map[string]string{}
		}
		payload, _ := json.Marshal(map[string]any{
			"apiVersion": "1.0",
			"method":     "list",
			"data": map[string]any{
				"streamProfile": profiles,
				"maxProfiles":   26,
			},
		})
		return &sdk.HTTPResponse{Status: http.StatusOK, Body: payload}, nil

	case parsed.Path == "/axis-cgi/streamstatus.cgi":
		return &sdk.HTTPResponse{
			Status: http.StatusMethodNotAllowed,
			Body:   []byte(`{"apiVersion":"1.0","error":{"code":2107,"message":"Transport Level Error"}}`),
		}, nil

	default:
		return &sdk.HTTPResponse{Status: http.StatusNotFound}, nil
	}
}

func TestAxisOS11DigestInventoryAndDefaultStream(t *testing.T) {
	for _, alg := range []string{"MD5", "SHA-256"} {
		t.Run("digest_"+alg, func(t *testing.T) {
			camera := &syntheticAxisOS11Camera{
				algorithm:          alg,
				requireDigest:      true,
				allowAllProperties: false, // operator/viewer account falls back to getAllUnrestrictedProperties
				customProfiles:     nil,   // factory default camera with zero custom stream profiles
			}

			rawCfg, err := json.Marshal(map[string]any{
				"host":                 "192.0.2.20:8443",
				"scheme":               "https",
				"username":             fakeDigestUser,
				"password":             fakeDigestPassword,
				"rtsp_port":            8554,
				"insecure_skip_verify": true,
				"discover_streams":     true,
			})
			if err != nil {
				t.Fatalf("marshal config: %v", err)
			}

			capture, err := sdk.RunLocalHost(sdk.LocalHostOptions{
				ConfigJSON:  rawCfg,
				HTTPHandler: camera.handle,
			}, func() error {
				run_check()
				return nil
			})
			if err != nil {
				t.Fatalf("local host run: %v", err)
			}

			var result struct {
				Status  string            `json:"status"`
				Summary string            `json:"summary"`
				Details string            `json:"details"`
				Labels  map[string]string `json:"labels"`
			}
			if err := json.Unmarshal(capture.ResultJSON, &result); err != nil {
				t.Fatalf("decode result: %v", err)
			}
			if result.Status != string(sdk.StatusOK) {
				t.Fatalf("status = %q, want OK (summary=%q details=%s)", result.Status, result.Summary, result.Details)
			}
			if result.Labels["camera_model"] != "Q1999-TEST" {
				t.Fatalf("camera_model = %q, want Q1999-TEST", result.Labels["camera_model"])
			}

			var details ResultDetails
			if err := json.Unmarshal([]byte(result.Details), &details); err != nil {
				t.Fatalf("decode details: %v", err)
			}
			if details.DeviceInfo["SerialNumber"] != "INVENTEDSN001" {
				t.Fatalf("SerialNumber = %q, want INVENTEDSN001", details.DeviceInfo["SerialNumber"])
			}
			if details.DeviceInfo["MACAddress"] != "02:00:5E:10:00:01" {
				t.Fatalf("MACAddress = %q, want 02:00:5E:10:00:01", details.DeviceInfo["MACAddress"])
			}
			if details.Metadata["auth_scheme"] != "digest" {
				t.Fatalf("auth_scheme = %#v, want digest", details.Metadata["auth_scheme"])
			}
			if len(details.Streams) != 1 {
				t.Fatalf("expected 1 synthesized default stream, got %d (%+v)", len(details.Streams), details.Streams)
			}
			if details.Streams[0].ID != "default" || details.Streams[0].Source != "default" {
				t.Fatalf("unexpected default stream: %+v", details.Streams[0])
			}
			wantURL := "rtsp://192.0.2.20:8554/axis-media/media.amp?videocodec=h264"
			if details.Streams[0].URL != wantURL {
				t.Fatalf("stream URL = %q, want %q", details.Streams[0].URL, wantURL)
			}
			if len(details.CameraDescriptors) != 1 || details.CameraDescriptors[0].DisplayName != "AXIS Q1999-TEST Synthetic Thermal Camera" {
				t.Fatalf("unexpected descriptor: %+v", details.CameraDescriptors)
			}
			if camera.wwwAuthenticateOffered != 1 {
				t.Fatalf("expected nonce reuse after 1 challenge, got %d challenges", camera.wwwAuthenticateOffered)
			}
			if camera.basicAuthorizations != 0 {
				t.Fatalf("camera offering Digest received %d Basic authorizations", camera.basicAuthorizations)
			}
			if len(camera.invalidVAPIXRequests) != 0 {
				t.Fatalf("camera received requests outside the VAPIX contract: %q", camera.invalidVAPIXRequests)
			}
			if got := strings.Join(camera.deviceInfoMethods, ","); got != "getAllProperties,getAllUnrestrictedProperties" {
				t.Fatalf("basicdeviceinfo methods = %q, want getAllProperties then getAllUnrestrictedProperties", got)
			}
			if camera.digestAuthorizedCount < 4 {
				t.Fatalf("expected multiple Digest-authenticated calls, got %d", camera.digestAuthorizedCount)
			}
			if strings.Contains(string(capture.ResultJSON), fakeDigestPassword) {
				t.Fatalf("result leaked password: %s", capture.ResultJSON)
			}
		})
	}
}

func TestAxisOS11SourceResolutionWithDigestAndDefaultProfile(t *testing.T) {
	camera := &syntheticAxisOS11Camera{
		algorithm:     "MD5",
		requireDigest: true,
	}

	rawCfg, err := json.Marshal(map[string]any{
		"host":      "192.0.2.20:8443",
		"scheme":    "https",
		"username":  fakeDigestUser,
		"password":  fakeDigestPassword,
		"rtsp_port": 8554,
		sdk.CameraSourceResolutionRequestConfigKey: map[string]any{
			"schema":            sdk.CameraSourceResolutionRequestSchemaV1,
			"vendor_camera_id":  "INVENTEDSN001",
			"vendor_profile_id": "default",
		},
	})
	if err != nil {
		t.Fatalf("marshal config: %v", err)
	}

	capture, err := sdk.RunLocalHost(sdk.LocalHostOptions{
		ConfigJSON:  rawCfg,
		HTTPHandler: camera.handle,
	}, func() error {
		run_check()
		return nil
	})
	if err != nil {
		t.Fatalf("local host run: %v", err)
	}

	var resolution sdk.CameraSourceResolution
	if err := json.Unmarshal(capture.ResultJSON, &resolution); err != nil {
		t.Fatalf("decode resolution: %v", err)
	}
	wantURL := (&url.URL{
		Scheme:   "rtsp",
		User:     url.UserPassword(fakeDigestUser, fakeDigestPassword),
		Host:     "192.0.2.20:8554",
		Path:     "/axis-media/media.amp",
		RawQuery: "videocodec=h264",
	}).String()
	if resolution.URL != wantURL {
		t.Fatalf("resolved url = %q, want %q (failure=%q %q)", resolution.URL, wantURL, resolution.FailureClass, resolution.FailureDetail)
	}
	if len(camera.invalidVAPIXRequests) != 0 {
		t.Fatalf("camera received requests outside the VAPIX contract: %q", camera.invalidVAPIXRequests)
	}
}

func TestAxisWebSocketDigestHeaderSelection(t *testing.T) {
	camera := &syntheticAxisOS11Camera{
		algorithm:     "MD5",
		requireDigest: true,
	}
	cfg := defaultConfig()
	cfg.Host = "192.0.2.20"
	cfg.Scheme = "https"
	cfg.Username = fakeDigestUser
	cfg.Password = fakeDigestPassword

	client, err := newAxisHTTPClient(cfg, 0)
	if err != nil {
		t.Fatalf("newAxisHTTPClient: %v", err)
	}

	var header string
	_, err = sdk.RunLocalHost(sdk.LocalHostOptions{
		ConfigJSON:  []byte(`{}`),
		HTTPHandler: camera.handle,
	}, func() error {
		header = client.BuildWebSocketAuthHeader(context.Background(), "/vapix/ws-data-stream?sources=events")
		return nil
	})
	if err != nil {
		t.Fatalf("RunLocalHost: %v", err)
	}
	if !strings.HasPrefix(header, "Digest ") {
		t.Fatalf("expected Digest auth header for websocket, got %q", header)
	}
	if !camera.verifyDigest(http.MethodGet, "/vapix/ws-data-stream?sources=events", header) {
		t.Fatalf("generated websocket Digest header failed verification: %q", header)
	}
}

func TestParseDigestChallengeSkipsUnsupportedQOP(t *testing.T) {
	header := `Digest realm="AXIS_TEST", nonce="n2", algorithm=SHA-256, qop="auth-int", Digest realm="AXIS_TEST", nonce="n1", algorithm=MD5, qop="auth"`
	ch, ok := parseDigestChallenge(header)
	if !ok || ch.nonce != "n1" {
		t.Fatalf("challenge = %+v, %v; want the MD5 qop=auth challenge n1", ch, ok)
	}
	if _, ok := parseDigestChallenge(`Digest realm="AXIS_TEST", nonce="n3", algorithm=MD5`); !ok {
		t.Fatal("expected a challenge without qop to remain usable")
	}
}

func TestParseDigestChallengePrefersSHA256OverMD5(t *testing.T) {
	header := `Basic realm="AXIS", Digest realm="AXIS_TEST", nonce="n1", algorithm=MD5, qop="auth", Digest realm="AXIS_TEST", nonce="n2", algorithm=SHA-256, qop="auth"`
	ch, ok := parseDigestChallenge(header)
	if !ok {
		t.Fatal("expected digest challenge to parse")
	}
	if ch.algorithm != "SHA-256" || ch.nonce != "n2" {
		t.Fatalf("expected SHA-256 challenge n2, got %+v", ch)
	}
}

// RFC 7616 section 3.9.1 publishes this exchange (user "Mufasa", password
// "Circle of Life") together with the expected response for each algorithm.
func TestAxisHTTPClientDigestMatchesRFC7616Example(t *testing.T) {
	const (
		rfcRealm  = "http-auth@example.org"
		rfcNonce  = "7ypf/xlj9XXwfDPEoM4URrv/xwf94BcCAzFZH4GiTo0v"
		rfcOpaque = "FQhe/qaU925kfnzjCev0ciny7QMkPqMAFRtzCUYo5tdS"
		rfcCNonce = "f2/wE4q74E6zIJEtWaHKaf5wv/H5QzzpXusqGemxURZJ"
		rfcURI    = "/dir/index.html"
	)
	cases := []struct {
		algorithm    string
		wantResponse string
	}{
		{algorithm: "MD5", wantResponse: "8ca523f5e9506fed4657c9700eebdbec"},
		{algorithm: "SHA-256", wantResponse: "753927fa0e85d155564e2e272a28d1802ca10daf4496794697cf8db5856cb6c1"},
	}

	originalCNonce := digestCNonce
	defer func() { digestCNonce = originalCNonce }()
	digestCNonce = func(uint64) string { return rfcCNonce }

	for _, tc := range cases {
		t.Run(tc.algorithm, func(t *testing.T) {
			cfg := defaultConfig()
			cfg.Host = "www.example.org"
			cfg.Scheme = "http"
			cfg.Username = "Mufasa"
			cfg.Password = "Circle of Life"
			client, err := newAxisHTTPClient(cfg, 0)
			if err != nil {
				t.Fatalf("newAxisHTTPClient: %v", err)
			}

			var authorizations []string
			handler := func(_ context.Context, req sdk.HTTPRequest) (*sdk.HTTPResponse, error) {
				auth := req.Headers["Authorization"]
				authorizations = append(authorizations, auth)
				if auth == "" {
					return &sdk.HTTPResponse{
						Status: http.StatusUnauthorized,
						Headers: map[string]string{
							"Www-Authenticate": `Digest realm="` + rfcRealm + `", qop="auth, auth-int", algorithm=` + tc.algorithm +
								`, nonce="` + rfcNonce + `", opaque="` + rfcOpaque + `"`,
						},
					}, nil
				}
				return &sdk.HTTPResponse{Status: http.StatusOK}, nil
			}

			var status int
			_, err = sdk.RunLocalHost(sdk.LocalHostOptions{ConfigJSON: []byte(`{}`), HTTPHandler: handler}, func() error {
				resp, getErr := client.GetContext(context.Background(), rfcURI)
				if getErr != nil {
					return getErr
				}
				status = resp.Status
				return nil
			})
			if err != nil {
				t.Fatalf("RunLocalHost: %v", err)
			}
			if status != http.StatusOK || len(authorizations) != 2 || authorizations[0] != "" {
				t.Fatalf("status = %d, authorizations = %q; want an unauthenticated probe then one Digest retry", status, authorizations)
			}
			if !strings.HasPrefix(authorizations[1], "Digest ") {
				t.Fatalf("retry authorization = %q, want Digest", authorizations[1])
			}
			fields := extractAllDigestFields(strings.TrimPrefix(authorizations[1], "Digest "))
			want := map[string]string{
				"username":  "Mufasa",
				"realm":     rfcRealm,
				"nonce":     rfcNonce,
				"uri":       rfcURI,
				"algorithm": tc.algorithm,
				"qop":       "auth",
				"nc":        "00000001",
				"cnonce":    rfcCNonce,
				"opaque":    rfcOpaque,
				"response":  tc.wantResponse,
			}
			for key, value := range want {
				if fields[key] != value {
					t.Fatalf("%s = %q, want %q (header %q)", key, fields[key], value, authorizations[1])
				}
			}
		})
	}
}

func TestAxisHTTPClientFallsBackToBasicWithoutDigestChallenge(t *testing.T) {
	cfg := defaultConfig()
	cfg.Host = "192.0.2.20"
	cfg.Scheme = "https"
	cfg.Username = fakeDigestUser
	cfg.Password = fakeDigestPassword
	client, err := newAxisHTTPClient(cfg, 0)
	if err != nil {
		t.Fatalf("newAxisHTTPClient: %v", err)
	}

	// RFC 7617: Basic credentials are base64("user:password").
	wantBasic := "Basic " + base64.StdEncoding.EncodeToString([]byte(fakeDigestUser+":"+fakeDigestPassword))
	var authorizations []string
	handler := func(_ context.Context, req sdk.HTTPRequest) (*sdk.HTTPResponse, error) {
		auth := req.Headers["Authorization"]
		authorizations = append(authorizations, auth)
		if auth != wantBasic {
			return &sdk.HTTPResponse{
				Status:  http.StatusUnauthorized,
				Headers: map[string]string{"Www-Authenticate": `Basic realm="AXIS_INVENTED0001"`},
			}, nil
		}
		return &sdk.HTTPResponse{Status: http.StatusOK}, nil
	}

	statuses := make([]int, 0, 2)
	_, err = sdk.RunLocalHost(sdk.LocalHostOptions{ConfigJSON: []byte(`{}`), HTTPHandler: handler}, func() error {
		for i := 0; i < 2; i++ {
			resp, getErr := client.GetContext(context.Background(), axisBasicDeviceInfoPath)
			if getErr != nil {
				return getErr
			}
			statuses = append(statuses, resp.Status)
		}
		return nil
	})
	if err != nil {
		t.Fatalf("RunLocalHost: %v", err)
	}
	if len(statuses) != 2 || statuses[0] != http.StatusOK || statuses[1] != http.StatusOK {
		t.Fatalf("statuses = %v, want two OK responses", statuses)
	}
	wantSequence := []string{"", wantBasic, wantBasic}
	if strings.Join(authorizations, "|") != strings.Join(wantSequence, "|") {
		t.Fatalf("authorizations = %q, want unauthenticated probe then Basic", authorizations)
	}
}

func TestAxisHTTPClientSwitchesFromDigestToBasic(t *testing.T) {
	cfg := defaultConfig()
	cfg.Host = "192.0.2.20"
	cfg.Scheme = "https"
	cfg.Username = fakeDigestUser
	cfg.Password = fakeDigestPassword
	client, err := newAxisHTTPClient(cfg, 0)
	if err != nil {
		t.Fatalf("newAxisHTTPClient: %v", err)
	}

	wantBasic := "Basic " + base64.StdEncoding.EncodeToString([]byte(fakeDigestUser+":"+fakeDigestPassword))
	digestOffered := true
	var authorizations []string
	handler := func(_ context.Context, req sdk.HTTPRequest) (*sdk.HTTPResponse, error) {
		auth := req.Headers["Authorization"]
		authorizations = append(authorizations, auth)
		switch {
		case digestOffered && strings.HasPrefix(auth, "Digest "):
			return &sdk.HTTPResponse{Status: http.StatusOK}, nil
		case digestOffered:
			return &sdk.HTTPResponse{
				Status: http.StatusUnauthorized,
				Headers: map[string]string{
					"Www-Authenticate": `Digest realm="` + fakeDigestRealm + `", nonce="` + fakeDigestNonce + `", qop="auth"`,
				},
			}, nil
		case auth == wantBasic:
			return &sdk.HTTPResponse{Status: http.StatusOK}, nil
		default:
			return &sdk.HTTPResponse{
				Status:  http.StatusUnauthorized,
				Headers: map[string]string{"Www-Authenticate": `Basic realm="` + fakeDigestRealm + `"`},
			}, nil
		}
	}

	var wsHeader string
	_, err = sdk.RunLocalHost(sdk.LocalHostOptions{ConfigJSON: []byte(`{}`), HTTPHandler: handler}, func() error {
		if _, getErr := client.GetContext(context.Background(), axisBasicDeviceInfoPath); getErr != nil {
			return getErr
		}
		digestOffered = false
		for i := 0; i < 2; i++ {
			resp, getErr := client.GetContext(context.Background(), axisBasicDeviceInfoPath)
			if getErr != nil {
				return getErr
			}
			if resp.Status != http.StatusOK {
				t.Errorf("request %d after the switch: status %d", i, resp.Status)
			}
		}
		wsHeader = client.BuildWebSocketAuthHeader(context.Background(), "/vapix/ws-data-stream?sources=events")
		return nil
	})
	if err != nil {
		t.Fatalf("RunLocalHost: %v", err)
	}
	if len(authorizations) != 5 || authorizations[3] != wantBasic || authorizations[4] != wantBasic {
		t.Fatalf("authorizations = %q; want Basic on every request after the camera switched to Basic", authorizations)
	}
	if wsHeader != wantBasic {
		t.Fatalf("websocket authorization = %q, want Basic", wsHeader)
	}
}
