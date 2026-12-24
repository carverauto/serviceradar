package main

import (
	"context"
	"net/http"
	"reflect"
	"strings"
	"testing"

	"github.com/carverauto/serviceradar-sdk-go/v2/sdk"
)

// strictDigestCamera is a PTZ camera that checks every Digest answer and accepts
// each request count of a nonce once, in rising order.
type strictDigestCamera struct {
	verifier *syntheticAxisOS11Camera
	lastNC   string
	// expired makes the camera refuse the next answer, as after a restart.
	expired bool
	log     []string
}

func (c *strictDigestCamera) handle(ctx context.Context, req sdk.HTTPRequest) (*sdk.HTTPResponse, error) {
	nc := extractAllDigestFields(strings.TrimPrefix(req.Headers["Authorization"], "Digest "))["nc"]
	if c.expired || nc <= c.lastNC {
		c.expired, c.lastNC = false, ""
		delete(req.Headers, "Authorization")
	}
	resp, err := c.verifier.handle(ctx, req)
	if err != nil || resp.Status == http.StatusUnauthorized {
		c.log = append(c.log, "challenge")
		return resp, err
	}
	c.lastNC = nc
	path := strings.TrimPrefix(req.URL, "https://192.0.2.20")
	c.log = append(c.log, "GET "+path)
	if path == axisParamPTZPath {
		body := axisMechanicalPTZ + axisPTZSupport("true", "true", "true", "false")
		return &sdk.HTTPResponse{Status: http.StatusOK, Body: []byte(body)}, nil
	}
	return &sdk.HTTPResponse{Status: http.StatusNoContent}, nil
}

// Each command is a new plugin run. The locator carries the camera's challenge
// from one to the next, so that only the first asks for it, and a challenge the
// camera has dropped costs one request more, never the command.
func TestAxisPTZCommandsReuseTheDigestChallenge(t *testing.T) {
	camera := &strictDigestCamera{verifier: &syntheticAxisOS11Camera{algorithm: "SHA-256", requireDigest: true}}
	locator := ""
	run := func(request map[string]any, want ...string) {
		t.Helper()
		request["vendor_camera_id"] = "192.0.2.20"
		request["locator"] = locator
		camera.log = nil
		got := runAxisPTZRequest(t, map[string]any{
			"host": "192.0.2.20", "scheme": "https", "username": fakeDigestUser, "password": fakeDigestPassword,
		}, request, camera.handle)
		if got.FailureClass != "" || !reflect.DeepEqual(camera.log, want) {
			t.Fatalf("%v: class %q, requests %q, want %q", request["action"], got.FailureClass, camera.log, want)
		}
		if strings.Contains(got.Locator, fakeDigestPassword) {
			t.Fatal("the locator holds the password")
		}
		locator = got.Locator
	}

	run(map[string]any{"action": "open"}, "challenge", wantAxisPTZProbe)
	run(map[string]any{"action": "move", "pan": -40}, wantAxisPTZLeft)
	run(map[string]any{"action": "stop"}, wantAxisPTZStop)

	camera.expired = true
	run(map[string]any{"action": "stop"}, "challenge", wantAxisPTZStop)
	run(map[string]any{"action": "move", "pan": -40}, wantAxisPTZLeft)
}
