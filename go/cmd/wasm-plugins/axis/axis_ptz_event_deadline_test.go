package main

import (
	"context"
	"net/http"
	"testing"
	"time"

	"github.com/carverauto/serviceradar-sdk-go/v2/sdk"
)

// axisHostCall is one blocking call the plugin handed the host: the timeout it
// asked for and the maximum budget available when the plugin chose that timeout.
type axisHostCall struct {
	step    string
	timeout time.Duration
	budget  time.Duration
}

// recordingAxisEventWebSocket answers every read with a configure
// acknowledgement, which is not an event, so the plugin keeps reading.
type recordingAxisEventWebSocket struct {
	deadline  time.Time
	remaining time.Duration
	readDelay time.Duration
	calls     *[]axisHostCall
}

func (s *recordingAxisEventWebSocket) finish() {
	s.remaining = time.Until(s.deadline)
}

func (s *recordingAxisEventWebSocket) Send(_ []byte, timeout time.Duration) error {
	defer s.finish()
	*s.calls = append(*s.calls, axisHostCall{step: "send", timeout: timeout, budget: s.remaining})
	return nil
}

func (s *recordingAxisEventWebSocket) Recv(buf []byte, timeout time.Duration) (int, error) {
	defer s.finish()
	*s.calls = append(*s.calls, axisHostCall{step: "read", timeout: timeout, budget: s.remaining})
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
			// SDK dispatch and executor scheduling can delay the host callback.
			// Bound the request by the time left when the preceding step
			// returned, before the plugin calculates its next timeout.
			socket := &recordingAxisEventWebSocket{deadline: deadline, remaining: tc.window, readDelay: tc.readDelay, calls: &calls}
			ctx := axisDeadlineContext{Context: context.Background(), deadline: deadline}

			origDial := axisEventWebSocketConnect
			t.Cleanup(func() { axisEventWebSocketConnect = origDial })
			axisEventWebSocketConnect = func(_ string, _ map[string]string, timeout time.Duration, _ bool) (axisEventWebSocket, error) {
				defer socket.finish()
				calls = append(calls, axisHostCall{step: "connect", timeout: timeout, budget: socket.remaining})
				if tc.dialLeaves > 0 {
					time.Sleep(time.Until(deadline) - tc.dialLeaves)
				}
				return socket, nil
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
					defer socket.finish()
					calls = append(calls, axisHostCall{
						step:    "authentication probe",
						timeout: time.Duration(req.TimeoutMS) * time.Millisecond,
						budget:  socket.remaining,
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
				if call.timeout > call.budget {
					t.Fatalf("%s asked the host for %v with at most %v available (calls %+v)", call.step, call.timeout, call.budget, calls)
				}
			}
		})
	}
}
