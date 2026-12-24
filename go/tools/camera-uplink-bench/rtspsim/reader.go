package rtspsim

import (
	"context"
	"errors"
	"fmt"
	"time"

	"github.com/bluenviron/gortsplib/v5"
	"github.com/bluenviron/gortsplib/v5/pkg/base"
	"github.com/bluenviron/gortsplib/v5/pkg/format"
	"github.com/pion/rtp"

	"github.com/carverauto/serviceradar/go/tools/camera-uplink-bench/meter"
	"github.com/carverauto/serviceradar/go/tools/camera-uplink-bench/synth"
)

var errNoVideo = errors.New("server offers no H.264 video")

// Read plays the server's cameras over TCP, counts their frames and discards them.
// It runs until ctx ends or a camera fails.
func Read(ctx context.Context, address string, cameras int, m *meter.Meter, ready func()) error {
	ended := make(chan error, cameras)
	for id := range uint32(cameras) {
		client, err := play(URL(address, id), m)
		if err != nil {
			return fmt.Errorf("play camera %d: %w", id, err)
		}
		defer client.Close()
		go func() { ended <- client.Wait() }()
	}
	ready()
	select {
	case <-ctx.Done():
		return nil
	case err := <-ended:
		return err
	}
}

func play(address string, m *meter.Meter) (*gortsplib.Client, error) {
	target, err := base.ParseURL(address)
	if err != nil {
		return nil, err
	}
	protocol := gortsplib.ProtocolTCP
	client := &gortsplib.Client{Scheme: target.Scheme, Host: target.Host, Protocol: &protocol}
	if err := client.Start(); err != nil {
		return nil, err
	}
	if err := receive(client, target, m); err != nil {
		client.Close()
		return nil, err
	}
	return client, nil
}

func receive(client *gortsplib.Client, target *base.URL, m *meter.Meter) error {
	session, _, err := client.Describe(target)
	if err != nil {
		return err
	}
	var h264 *format.H264
	media := session.FindFormat(&h264)
	if media == nil {
		return errNoVideo
	}
	decoder, err := h264.CreateDecoder()
	if err != nil {
		return err
	}
	if _, err := client.Setup(session.BaseURL, media, 0, 0); err != nil {
		return err
	}
	client.OnPacketRTP(media, h264, func(packet *rtp.Packet) {
		// A frame that does not decode shows as a missing number.
		if units, err := decoder.Decode(packet); err == nil {
			record(units, m)
		}
	})
	_, err = client.Play(nil)
	return err
}

func record(units [][]byte, m *meter.Meter) {
	now := time.Now()
	size := 0
	for _, unit := range units {
		size += len(unit)
	}
	for _, unit := range units {
		if tag, err := synth.ParseTag(unit); err == nil {
			m.Record(tag, size, false, now)
			return
		}
	}
}
