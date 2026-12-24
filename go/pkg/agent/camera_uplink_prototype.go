//go:build uplink_prototype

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

package agent

import (
	"context"

	"github.com/carverauto/serviceradar/go/pkg/agentgateway"
	"github.com/carverauto/serviceradar/go/pkg/logger"
)

// UplinkPrototypeFrame is one H.264 access unit of a synthetic camera.
type UplinkPrototypeFrame struct {
	Payload  []byte
	Sequence uint64
	PTS      int64
	Keyframe bool
}

// UplinkPrototypeSource stands in for a camera. Recv blocks until the next frame.
type UplinkPrototypeSource interface {
	Recv(ctx context.Context) (UplinkPrototypeFrame, error)
}

// UplinkPrototypeCamera is one relay to run. With Source set the RTSP receiver is
// not used; otherwise the production receiver reads SourceURL.
type UplinkPrototypeCamera struct {
	RelaySessionID string
	CameraSourceID string
	SourceURL      string
	Source         UplinkPrototypeSource
}

// UplinkPrototype runs the production camera relay manager for the uplink bench,
// over StreamMedia or today's UploadMedia. It is compiled only into the bench.
type UplinkPrototype struct {
	agentID string
	manager *cameraRelayManager
	sources map[string]UplinkPrototypeSource
}

// NewUplinkPrototype relays over the prototype StreamMedia, with at most
// streamsPerConnection cameras on each of clients.
func NewUplinkPrototype(agentID string, clients []*agentgateway.GatewayClient, streamsPerConnection int, log logger.Logger) *UplinkPrototype {
	prototype := newUplinkPrototype(agentID, newMediaStreamPool(clients, streamsPerConnection), log)
	// A stream has no batch: every frame goes out as soon as it is there.
	prototype.manager.uploadBatchSize = 1
	return prototype
}

// NewUplinkComparison relays exactly as the agent does today: UploadMedia with its
// batches, on the one gateway connection.
func NewUplinkComparison(agentID string, client *agentgateway.GatewayClient, log logger.Logger) *UplinkPrototype {
	return newUplinkPrototype(agentID, client, log)
}

func newUplinkPrototype(agentID string, gateway cameraRelayGateway, log logger.Logger) *UplinkPrototype {
	prototype := &UplinkPrototype{
		agentID: agentID,
		manager: newCameraRelayManager(gateway, log),
		sources: make(map[string]UplinkPrototypeSource),
	}
	receiver := prototype.manager.sourceFactory
	prototype.manager.sourceFactory = func(spec cameraRelaySessionSpec) (cameraRelayChunkStream, error) {
		if source := prototype.sources[spec.RelaySessionID]; source != nil {
			return uplinkPrototypeStream{source: source}, nil
		}
		return receiver(spec)
	}
	return prototype
}

// Start opens the camera's relay and returns once media is about to flow. Call it
// from one goroutine. The relay runs until ctx ends or it fails.
func (p *UplinkPrototype) Start(ctx context.Context, camera UplinkPrototypeCamera) error {
	p.sources[camera.RelaySessionID] = camera.Source
	_, err := p.manager.Start(ctx, cameraRelaySessionSpec{
		RelaySessionID:  camera.RelaySessionID,
		AgentID:         p.agentID,
		CameraSourceID:  camera.CameraSourceID,
		StreamProfileID: "main",
		LeaseToken:      "uplink-bench",
		SourceURL:       camera.SourceURL,
		RTSPTransport:   cameraRelayRTSPTransportTCP,
		CodecHint:       "h264",
		ContainerHint:   "annexb",
	})
	return err
}

// Running is the number of relays that are still up.
func (p *UplinkPrototype) Running() int {
	p.manager.mu.Lock()
	defer p.manager.mu.Unlock()
	return len(p.manager.sessions)
}

type uplinkPrototypeStream struct {
	source UplinkPrototypeSource
}

func (s uplinkPrototypeStream) Recv(ctx context.Context) (*cameraRelayChunk, error) {
	frame, err := s.source.Recv(ctx)
	if err != nil {
		return nil, err
	}
	return &cameraRelayChunk{
		TrackID:       "video",
		Payload:       frame.Payload,
		Sequence:      frame.Sequence,
		PTS:           frame.PTS,
		DTS:           frame.PTS,
		Keyframe:      frame.Keyframe,
		Codec:         "h264",
		PayloadFormat: "annexb",
	}, nil
}

func (uplinkPrototypeStream) Close() error { return nil }
