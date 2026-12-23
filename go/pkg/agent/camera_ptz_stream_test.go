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
	"io"
	"testing"
	"testing/synctest"

	"github.com/stretchr/testify/require"

	"github.com/carverauto/serviceradar/proto"
)

// scriptedControlStream delivers frames in order and ends when they run out.
type scriptedControlStream struct {
	fakeControlStreamClient
	frames chan *proto.ControlStreamResponse
}

func (s *scriptedControlStream) Recv() (*proto.ControlStreamResponse, error) {
	if frame, ok := <-s.frames; ok {
		return frame, nil
	}
	return nil, io.EOF
}

func TestControlStreamCarriesCameraPTZAndItsLossStopsTheCamera(t *testing.T) {
	t.Parallel()
	dir := t.TempDir()
	synctest.Test(t, func(t *testing.T) {
		rig := newPTZRig(dir)
		loop := &PushLoop{logger: createTestLogger(), stopCh: make(chan struct{}), cameraPTZ: rig.manager}
		stream := &scriptedControlStream{frames: make(chan *proto.ControlStreamResponse)}
		ended := make(chan error, 1)
		go func() { ended <- loop.handleControlStream(t.Context(), stream, newControlStreamSender(stream)) }()

		for _, frame := range []*proto.CameraPtzRequest{
			{SessionId: "s1", Seq: 1, Action: &proto.CameraPtzRequest_Open{
				Open: &proto.CameraPtzOpen{PluginAssignmentId: "assignment-example", VendorCameraId: ptzCam},
			}},
			{SessionId: "s1", Seq: 2, Action: &proto.CameraPtzRequest_Move{
				Move: &proto.CameraPtzMove{HoldId: "press-1", Pan: 40},
			}},
		} {
			stream.frames <- &proto.ControlStreamResponse{
				Payload: &proto.ControlStreamResponse_CameraPtzRequest{CameraPtzRequest: frame},
			}
			synctest.Wait()
		}

		stream.mu.Lock()
		sent := stream.sent
		stream.mu.Unlock()
		require.Len(t, sent, 2)
		require.JSONEq(t, `{"pan_tilt":true}`, sent[0].GetCameraPtzEvent().GetOpened().GetCapabilitiesJson())
		require.Equal(t, uint64(2), sent[1].GetCameraPtzEvent().GetSeq())
		require.NotNil(t, sent[1].GetCameraPtzEvent().GetApplied())

		close(stream.frames)
		require.ErrorIs(t, <-ended, io.EOF)
		synctest.Wait()
		requests, _ := rig.took()
		require.Equal(t, []string{"0 open", "0 move 40,0,0", "0 stop"}, requests)
	})
}
