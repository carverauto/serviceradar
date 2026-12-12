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
	"errors"
	"time"

	coreaddon "github.com/carverauto/serviceradar/go/pkg/addon"
	addonpb "github.com/carverauto/serviceradar/proto/agent/addon/v1"
)

var errReturnUnavailable = errors.New("add-on return unavailable")

// DeliverReturn admits one outstanding return per instance. The durable queue
// stays in core. No runner lock is held during the RPC.
func (m *Manager) DeliverReturn(ctx context.Context, frame *addonpb.RecordReturnFrame) error {
	if frame.GetReturnId() == "" || frame.GetInstance() == "" || frame.GetAddonId() == "" || len(frame.GetPayload()) > coreaddon.MaxRecordReturnPayloadBytes {
		return errReturnUnavailable
	}
	m.mu.Lock()
	r := m.runners[frame.GetAddonId()]
	closed := m.closed
	m.mu.Unlock()
	if r == nil || closed {
		return errReturnUnavailable
	}
	client := r.reserveReturn(frame.GetInstance())
	if client == nil {
		return errReturnUnavailable
	}
	defer func() { r.mu.Lock(); r.returning = false; r.mu.Unlock() }()
	ctx, cancel := context.WithTimeout(ctx, 8*time.Second)
	defer cancel()
	frames, acks, err := client.StreamRecordReturns(ctx)
	if err != nil {
		return err
	}
	defer close(frames)
	select {
	case frames <- frame:
	case <-ctx.Done():
		return ctx.Err()
	}
	select {
	case id, ok := <-acks:
		if !ok || id != frame.GetReturnId() {
			return errReturnUnavailable
		}
		return nil
	case <-ctx.Done():
		return ctx.Err()
	}
}

func (r *runner) reserveReturn(instance string) coreaddon.RecordReturnClient {
	r.mu.Lock()
	defer r.mu.Unlock()
	target := r.spec.RecordInstance
	if target == "" {
		target = r.id
	}
	if r.returning || target != instance || r.returnClient == nil ||
		!recordRelayPermitted(r.spec.Capabilities, r.advertised) ||
		!hasCapability(r.spec.Capabilities, coreaddon.CapabilityRecordReturnV1) ||
		!hasCapability(r.advertised, coreaddon.CapabilityRecordReturnV1) {
		return nil
	}
	r.returning = true
	return r.returnClient
}
