// Package rtspsim serves the generated cameras over RTSP, and reads them back
// without an agent to prove the server and the network alone.
package rtspsim

import (
	"context"
	"errors"
	"fmt"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/bluenviron/gortsplib/v5"
	"github.com/bluenviron/gortsplib/v5/pkg/base"
	"github.com/bluenviron/gortsplib/v5/pkg/description"
	"github.com/bluenviron/gortsplib/v5/pkg/format"
	"github.com/bluenviron/gortsplib/v5/pkg/format/rtph264"

	"github.com/carverauto/serviceradar/go/tools/camera-uplink-bench/meter"
	"github.com/carverauto/serviceradar/go/tools/camera-uplink-bench/synth"
)

const (
	payloadType = 96
	pathPrefix  = "/camera/"
	// About four seconds of a 12 Mb/s camera, so that the server's queue is not what
	// a slow reader fails on.
	writeQueueSize = 8192
)

var errNoSuchCamera = errors.New("no such camera")

type server struct {
	// cameras is nil until every camera exists; gortsplib wants a started server first.
	cameras atomic.Pointer[[]*camera]
	meter   *meter.Meter
}

type camera struct {
	id     uint32
	stream *gortsplib.ServerStream
	media  *description.Media
	rtp    *rtph264.Encoder
}

// Serve publishes the plan's cameras on address and calls ready once they can be
// read. It runs until ctx ends. The meter counts how late each frame was sent.
func Serve(ctx context.Context, address string, plan synth.Plan, m *meter.Meter, ready func()) error {
	handler := &server{meter: m}
	rtsp := &gortsplib.Server{Handler: handler, RTSPAddress: address, WriteQueueSize: writeQueueSize}
	if err := rtsp.Start(); err != nil {
		return err
	}
	defer rtsp.Close()

	cameras := make([]*camera, 0, plan.Cameras)
	for id := range uint32(plan.Cameras) {
		camera, err := newCamera(rtsp, id)
		if err != nil {
			return err
		}
		defer camera.stream.Close()
		cameras = append(cameras, camera)
	}
	handler.cameras.Store(&cameras)

	start := time.Now()
	failed := make(chan error, plan.Cameras)
	var running sync.WaitGroup
	defer running.Wait()
	publishing, stop := context.WithCancel(ctx)
	defer stop()
	for _, camera := range cameras {
		running.Go(func() { failed <- handler.publish(publishing, camera, plan.Camera(camera.id, start)) })
	}
	ready()

	select {
	case <-ctx.Done():
		return nil
	case err := <-failed:
		return err
	}
}

func newCamera(rtsp *gortsplib.Server, id uint32) (*camera, error) {
	// The parameter sets travel in the stream, before every keyframe.
	h264 := &format.H264{PayloadTyp: payloadType, PacketizationMode: 1}
	encoder, err := h264.CreateEncoder()
	if err != nil {
		return nil, err
	}
	media := &description.Media{Type: description.MediaTypeVideo, Formats: []format.Format{h264}}
	stream := &gortsplib.ServerStream{Server: rtsp, Desc: &description.Session{Medias: []*description.Media{media}}}
	if err := stream.Initialize(); err != nil {
		return nil, err
	}
	return &camera{id: id, stream: stream, media: media, rtp: encoder}, nil
}

func (s *server) publish(ctx context.Context, camera *camera, source *synth.Camera) error {
	for {
		frame, tag, err := source.Next(ctx)
		if err != nil {
			return err
		}
		packets, err := camera.rtp.Encode(synth.SplitNALUs(frame.Payload))
		if err != nil {
			return fmt.Errorf("packetize camera %d: %w", camera.id, err)
		}
		timestamp := uint32(tag.Number * synth.ClockRate / synth.FramesPerSecond)
		for _, packet := range packets {
			packet.Timestamp = timestamp
			if err := camera.stream.WritePacketRTPWithNTP(camera.media, packet, tag.Due); err != nil {
				return fmt.Errorf("send camera %d: %w", camera.id, err)
			}
		}
		s.meter.Record(tag, len(frame.Payload), false, time.Now())
	}
}

func (s *server) find(path string) (*gortsplib.ServerStream, error) {
	cameras := s.cameras.Load()
	id, err := strconv.ParseUint(strings.TrimPrefix(path, pathPrefix), 10, 32)
	if err != nil || cameras == nil || id >= uint64(len(*cameras)) {
		return nil, errNoSuchCamera
	}
	return (*cameras)[id].stream, nil
}

// OnDescribe implements gortsplib.ServerHandlerOnDescribe.
func (s *server) OnDescribe(ctx *gortsplib.ServerHandlerOnDescribeCtx) (*base.Response, *gortsplib.ServerStream, error) {
	return s.answer(ctx.Path)
}

// OnSetup implements gortsplib.ServerHandlerOnSetup.
func (s *server) OnSetup(ctx *gortsplib.ServerHandlerOnSetupCtx) (*base.Response, *gortsplib.ServerStream, error) {
	return s.answer(ctx.Path)
}

// OnPlay implements gortsplib.ServerHandlerOnPlay.
func (*server) OnPlay(*gortsplib.ServerHandlerOnPlayCtx) (*base.Response, error) {
	return &base.Response{StatusCode: base.StatusOK}, nil
}

func (s *server) answer(path string) (*base.Response, *gortsplib.ServerStream, error) {
	stream, err := s.find(path)
	if err != nil {
		return &base.Response{StatusCode: base.StatusNotFound}, nil, err
	}
	return &base.Response{StatusCode: base.StatusOK}, stream, nil
}

// URL is where the server at address has the camera.
func URL(address string, camera uint32) string {
	return fmt.Sprintf("rtsp://%s%s%d", address, pathPrefix, camera)
}
