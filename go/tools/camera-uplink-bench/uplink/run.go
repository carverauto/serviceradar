//go:build uplink_prototype

// Package uplink runs the agent side of the bench, over the prototype StreamMedia
// or today's UploadMedia, and a Go receiver that takes the gateway's place.
package uplink

import (
	"context"
	"errors"
	"fmt"
	"time"

	"github.com/carverauto/serviceradar/go/pkg/agent"
	"github.com/carverauto/serviceradar/go/pkg/agentgateway"
	"github.com/carverauto/serviceradar/go/pkg/logger"
	"github.com/carverauto/serviceradar/go/pkg/models"
	"github.com/carverauto/serviceradar/go/tools/camera-uplink-bench/meter"
	"github.com/carverauto/serviceradar/go/tools/camera-uplink-bench/rtspsim"
	"github.com/carverauto/serviceradar/go/tools/camera-uplink-bench/synth"
)

const runningCheckInterval = time.Second

var errRelaysEnded = errors.New("camera relays ended during the run")

// Config is one agent's part of a run.
type Config struct {
	Gateway    string
	ServerName string
	CertDir    string
	AgentID    string
	Plan       synth.Plan
	// StreamsPerConnection sizes the media connections of StreamMedia.
	StreamsPerConnection int
	// UploadMedia runs today's agent path instead, on its one connection.
	UploadMedia bool
	// RTSP is the address of the synthetic cameras. Empty makes the frames here.
	RTSP string
}

// Run connects, waits for start, relays every camera and returns when ctx ends or a
// relay does. The meter counts how late each frame was handed to the relay.
func Run(
	ctx context.Context, config *Config, start <-chan struct{}, m *meter.Meter, log logger.Logger, ready func(),
) error {
	clients, err := connect(ctx, config, log)
	if err != nil {
		return err
	}
	defer func() {
		for _, client := range clients {
			_ = client.Disconnect()
		}
	}()

	ready()
	select {
	case <-ctx.Done():
		return nil
	case <-start:
	}

	var prototype *agent.UplinkPrototype
	if config.UploadMedia {
		prototype = agent.NewUplinkComparison(config.AgentID, clients[0], log)
	} else {
		prototype = agent.NewUplinkPrototype(config.AgentID, clients, config.StreamsPerConnection, log)
	}
	if err := startCameras(ctx, config, prototype, m); err != nil {
		return err
	}
	return watch(ctx, prototype, config.Plan.Cameras)
}

func connect(ctx context.Context, config *Config, log logger.Logger) ([]*agentgateway.GatewayClient, error) {
	count := 1
	if !config.UploadMedia {
		count = (config.Plan.Cameras + config.StreamsPerConnection - 1) / config.StreamsPerConnection
	}
	clients := make([]*agentgateway.GatewayClient, 0, count)
	for range count {
		client := agentgateway.NewGatewayClient(config.Gateway, &models.SecurityConfig{
			Mode:       models.SecurityModeMTLS,
			CertDir:    config.CertDir,
			ServerName: config.ServerName,
			Role:       models.RoleAgent,
			TLS: models.TLSConfig{
				CertFile: "agent.pem",
				KeyFile:  "agent-key.pem",
				CAFile:   "root.pem",
			},
		}, log)
		if err := client.Connect(ctx); err != nil {
			return clients, err
		}
		clients = append(clients, client)
	}
	return clients, nil
}

func startCameras(ctx context.Context, config *Config, prototype *agent.UplinkPrototype, m *meter.Meter) error {
	start := time.Now()
	for id := range uint32(config.Plan.Cameras) {
		camera := agent.UplinkPrototypeCamera{
			RelaySessionID: config.Plan.SessionID(id),
			CameraSourceID: fmt.Sprintf("camera-%05d", id),
		}
		if config.RTSP != "" {
			camera.SourceURL = rtspsim.URL(config.RTSP, id)
		} else {
			camera.Source = &generated{
				camera: config.Plan.Camera(id, start), blocked: synth.Blocked(camera.RelaySessionID), meter: m,
			}
		}
		if err := prototype.Start(ctx, camera); err != nil {
			return fmt.Errorf("start camera %d: %w", id, err)
		}
	}
	return nil
}

func watch(ctx context.Context, prototype *agent.UplinkPrototype, want int) error {
	ticker := time.NewTicker(runningCheckInterval)
	defer ticker.Stop()
	for {
		select {
		case <-ctx.Done():
			return nil
		case <-ticker.C:
			if running := prototype.Running(); running != want && ctx.Err() == nil {
				return fmt.Errorf("%w: %d of %d are left", errRelaysEnded, running, want)
			}
		}
	}
}

// generated is a camera whose frames are made in this process.
type generated struct {
	camera  *synth.Camera
	blocked bool
	meter   *meter.Meter
}

func (g *generated) Recv(ctx context.Context) (agent.UplinkPrototypeFrame, error) {
	frame, tag, err := g.camera.Next(ctx)
	if err != nil {
		return agent.UplinkPrototypeFrame{}, err
	}
	g.meter.Record(tag, len(frame.Payload), g.blocked, time.Now())
	return agent.UplinkPrototypeFrame{
		Payload:  frame.Payload,
		Sequence: tag.Number + 1,
		PTS:      int64(tag.Number * synth.ClockRate / synth.FramesPerSecond),
		Keyframe: frame.Keyframe,
	}, nil
}
