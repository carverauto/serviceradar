/*
 * Copyright 2025 Carver Automation Corporation.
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

package agent

import (
	"context"
	"path/filepath"

	"github.com/carverauto/serviceradar/go/pkg/logger"
	"github.com/carverauto/serviceradar/proto"
)

// cameraPTZEventBuffer holds the events of a stalled control stream. An event
// that does not fit is dropped: a stop must never wait for the stream.
const cameraPTZEventBuffer = 64

func newServerCameraPTZManager(server *Server, log logger.Logger) *cameraPTZManager {
	plugins := func() *PluginManager {
		if server == nil {
			return nil
		}
		server.mu.RLock()
		defer server.mu.RUnlock()
		return server.pluginManager
	}
	run := func(ctx context.Context, assignmentID string, request cameraPTZRequest) cameraPTZDocument {
		return plugins().RunCameraPTZ(ctx, assignmentID, request)
	}
	release := func(assignmentID string) { plugins().ReleaseCameraPTZ(assignmentID) }
	revision := func(assignmentID string) string { return plugins().CameraPTZRevision(assignmentID) }
	return newCameraPTZManager(run, release, revision, filepath.Join(defaultStateDir(), "agent", "camera-ptz"), log)
}

// serveCameraPTZ sends the PTZ events of one control stream until the returned
// function is called, which also stops every camera.
func (p *PushLoop) serveCameraPTZ(sender *controlStreamSender) func() {
	events := make(chan *proto.CameraPtzEvent, cameraPTZEventBuffer)
	go func() {
		for event := range events {
			if err := sender.Send(&proto.ControlStreamRequest{
				Payload: &proto.ControlStreamRequest_CameraPtzEvent{CameraPtzEvent: event},
			}); err != nil {
				p.logger.Debug().Err(err).Msg("Failed to send camera PTZ event")
			}
		}
	}()
	p.cameraPTZ.StreamOpened(func(event *proto.CameraPtzEvent) {
		select {
		case events <- event:
		default:
			p.logger.Warn().Msg("Dropped a camera PTZ event: the control stream is stalled")
		}
	})
	return func() {
		p.cameraPTZ.StreamLost()
		close(events)
	}
}
