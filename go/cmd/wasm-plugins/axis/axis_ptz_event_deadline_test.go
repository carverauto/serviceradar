package main

import (
	"context"
	"net/http"
	"testing"
	"time"

	"github.com/carverauto/serviceradar-sdk-go/v2/sdk"
)

// axisHostCall is one blocking call the plugin handed the host: the timeout it
// asked for and the time left before the event deadline when the call began.
type axisHostCall struct {
	step    string
	timeout time.Duration
	left    time.Duration
}

// recordingAxisEventWebSocket answers every read with a configure
// acknowledgement, which is not an event, so the plugin keeps reading.
type recordingAxisEventWebSocket struct {
	deadline  time.Time
	readDelay time.Duration
	calls     *[]axisHostCall
}

func (s *recordingAxisEventWebSocket) Send(_ []byte, timeout time.Duration) error {
	*s.calls = append(*s.calls, axisHostCall{step: "send", timeout: timeout, left: time.Until(s.deadline)})
	return nil
}

func (s *recordingAxisEventWebSocket) Recv(buf []byte, timeout time.Duration) (int, error) {
	*s.calls = append(*s.calls, axisHostCall{step: "read", timeout: timeout, left: time.Until(s.deadline)})
	wait := s.readDelay
	if timeout < wait {
		wait = timeout
	}
	if wait > 0 {
		time.Sleep(wait)
	}
	return copy(buf, `{"apiVersion":"1.0","method":"events:configure","data":{}}`), nil
}

func (s *recordingAxisEventWebSocket) Close() error { return nil }

// The host waits its own default for a timeout of zero whole milliseconds, so
// every call the event collection makes must ask for at least one and for no
// more than is left before the event deadline, after the time earlier steps
// took.
func TestAxisPTZEventStepsStayWithinTheEventDeadline(t *testing.T) {
	const configured = 2 * time.Second
	cases := []struct {
		name       string
		window     time.Duration
		probeDelay time.Duration
		// dialLeaves is the time the connect leaves before the deadline; zero
		// means the connect returns at once.
		dialLeaves time.Duration
		readDelay  time.Duration
	}{
		{name: "window shorter than the configured timeout", window: 150 * time.Millisecond, readDelay: 40 * time.Millisecond},
		{name: "setup uses most of the window", window: 120 * time.Millisecond, probeDelay: 60 * time.Millisecond, readDelay: 25 * time.Millisecond},
		{name: "connect ends under a millisecond before the deadline", window: 60 * time.Millisecond, dialLeaves: 500 * time.Microsecond},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			var calls []axisHostCall
			deadline := time.Now().Add(tc.window)
			ctx := axisDeadlineContext{Context: context.Background(), deadline: deadline}

			origDial := axisEventWebSocketConnect
			t.Cleanup(func() { axisEventWebSocketConnect = origDial })
			axisEventWebSocketConnect = func(_ string, _ map[string]string, timeout time.Duration, _ bool) (axisEventWebSocket, error) {
				calls = append(calls, axisHostCall{step: "connect", timeout: timeout, left: time.Until(deadline)})
				if tc.dialLeaves > 0 {
					time.Sleep(time.Until(deadline) - tc.dialLeaves)
				}
				return &recordingAxisEventWebSocket{deadline: deadline, readDelay: tc.readDelay, calls: &calls}, nil
			}

			cfg := defaultConfig()
			cfg.Host = "192.0.2.90"
			cfg.Scheme = "https"
			cfg.Username = "invented-user"
			cfg.Password = "invented-password"
			client, err := newAxisHTTPClient(cfg, configured)
			if err != nil {
				t.Fatalf("newAxisHTTPClient: %v", err)
			}

			_, err = sdk.RunLocalHost(sdk.LocalHostOptions{
				ConfigJSON: []byte(`{}`),
				HTTPHandler: func(_ context.Context, req sdk.HTTPRequest) (*sdk.HTTPResponse, error) {
					calls = append(calls, axisHostCall{
						step:    "authentication probe",
						timeout: time.Duration(req.TimeoutMS) * time.Millisecond,
						left:    time.Until(deadline),
					})
					time.Sleep(tc.probeDelay)
					return &sdk.HTTPResponse{Status: http.StatusOK}, nil
				},
			}, func() error {
				wsPath := axisEventsWSPath("events")
				header := client.BuildWebSocketAuthHeader(ctx, wsPath)
				collectAxisEvents(ctx, "https", cfg.Host, header, "events", "", configured, false)
				return nil
			})
			if err != nil {
				t.Fatalf("RunLocalHost: %v", err)
			}

			if len(calls) < 2 || calls[0].step != "authentication probe" || calls[1].step != "connect" {
				t.Fatalf("host calls = %+v, want the authentication probe and then the connect", calls)
			}
			for _, call := range calls {
				if call.timeout < time.Millisecond {
					t.Fatalf("%s asked the host for %v, under a whole millisecond (calls %+v)", call.step, call.timeout, calls)
				}
				// A few milliseconds of slack: the plugin reads the clock
				// before the host hands the call to the fake.
				if call.timeout > call.left+5*time.Millisecond {
					t.Fatalf("%s asked the host for %v with %v left before the deadline (calls %+v)", call.step, call.timeout, call.left, calls)
				}
			}
		})
	}
}
