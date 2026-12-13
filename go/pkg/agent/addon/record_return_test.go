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

package addon

import (
	"context"
	"testing"
	"time"

	coreaddon "github.com/carverauto/serviceradar/go/pkg/addon"
	addonpb "github.com/carverauto/serviceradar/proto/agent/addon/v1"
)

type returnTestClient struct {
	frames chan *addonpb.RecordReturnFrame
	acks   chan string
}

func (c returnTestClient) StreamRecordReturns(context.Context) (chan<- *addonpb.RecordReturnFrame, <-chan string, error) {
	return c.frames, c.acks, nil
}

func TestReturnAdmission(t *testing.T) {
	caps := []string{coreaddon.CapabilityRecordRelayV1, coreaddon.CapabilityRecordReturnV1}
	c := returnTestClient{make(chan *addonpb.RecordReturnFrame), make(chan string)}
	r := &runner{id: "sample", spec: Spec{ID: "sample", RecordInstance: "one", Capabilities: caps}, advertised: caps, returnClient: c}
	m := &Manager{runners: map[string]*runner{"sample": r}}
	ctx, cancel := context.WithTimeout(t.Context(), 2*time.Second)
	defer cancel()
	f := &addonpb.RecordReturnFrame{AddonId: "sample", Instance: "wrong", ReturnId: "r1", Payload: []byte{0, 255}}
	if m.DeliverReturn(ctx, f) == nil {
		t.Fatal("wrong instance")
	}
	f.Instance = "one"
	done := make(chan error, 1)
	go func() { done <- m.DeliverReturn(ctx, f) }()
	select {
	case got := <-c.frames:
		if got != f {
			t.Fatal("changed frame")
		}
	case <-ctx.Done():
		t.Fatal("missing frame")
	}
	// Relay status and the runner must remain available while the ack stalls.
	r.reportRecordRelayIdentity(nil)
	_ = r.snapshot()
	if m.DeliverReturn(ctx, f) == nil {
		t.Fatal("second delivery admitted")
	}
	select {
	case c.acks <- "r1":
	case <-ctx.Done():
		t.Fatal("missing ack receiver")
	}
	if err := <-done; err != nil {
		t.Fatal(err)
	}
	f.Payload = make([]byte, coreaddon.MaxRecordReturnPayloadBytes+1)
	if m.DeliverReturn(ctx, f) == nil {
		t.Fatal("oversize")
	}
}

func TestReturnAdmissionReplay(t *testing.T) {
	caps := []string{coreaddon.CapabilityRecordRelayV1, coreaddon.CapabilityRecordReturnV1}
	frame := &addonpb.RecordReturnFrame{AddonId: "sample", Instance: "one", ReturnId: "same"}
	for _, id := range []string{"wrong", "same", "same"} {
		c := returnTestClient{make(chan *addonpb.RecordReturnFrame, 1), make(chan string, 1)}
		c.acks <- id
		r := &runner{id: "sample", spec: Spec{ID: "sample", RecordInstance: "one", Capabilities: caps}, advertised: caps, returnClient: c}
		m := &Manager{runners: map[string]*runner{"sample": r}}
		err := m.DeliverReturn(t.Context(), frame)
		if (err == nil) != (id == frame.GetReturnId()) || len(c.frames) != 1 || <-c.frames != frame {
			t.Fatalf("ack %q: unexpected delivery result %v", id, err)
		}
	}
}
