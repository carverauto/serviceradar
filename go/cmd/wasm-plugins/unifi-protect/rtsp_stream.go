package main

import (
	"errors"
	"time"

	"github.com/carverauto/serviceradar-sdk-go/v2/sdk"
	"github.com/carverauto/serviceradar/contrib/plugins/go/internal/camerartsp"
)

var errProtectRTSPStreamIdle = errors.New("rtsp stream idle")

type protectRTSPReader interface {
	Read([]byte, time.Duration) (int, error)
	Close() error
}

type protectRTSPSession struct {
	reader   protectRTSPReader
	initial  []byte
	teardown func() error
}

var (
	newProtectRTSPSession    = openProtectRTSPSession
	openProtectMediaSessionF = openProtectMediaSession
	writeProtectMediaF       = writeProtectMedia
	heartbeatProtectMediaF   = heartbeatProtectMedia
	closeProtectMediaF       = closeProtectMedia
	protectNow               = time.Now
)

func streamProtectRTSP(cfg StreamConfig, timeout time.Duration, sourceURL string) error {
	session, err := newProtectRTSPSession(cfg, timeout, sourceURL)
	if err != nil {
		return err
	}
	closeReason := "rtsp stream closed"
	defer func() {
		if session.teardown != nil {
			_ = session.teardown()
		}
		if session.reader != nil {
			_ = session.reader.Close()
		}
	}()

	stream, err := openProtectMediaSessionF(protectMediaOpenRequest{
		TrackID:       "video",
		Codec:         "h264",
		PayloadFormat: "annexb",
	})
	if err != nil {
		return err
	}
	defer func() { _ = closeProtectMediaF(stream, closeReason) }()

	bridge := camerartsp.Bridge{
		Now: protectNow, IdleError: errProtectRTSPStreamIdle,
		Write: func(meta sdk.CameraMediaChunkMetadata, data []byte) error {
			return writeProtectMediaF(stream, meta, data)
		},
		Heartbeat: func(meta sdk.CameraMediaHeartbeat) error {
			return heartbeatProtectMediaF(stream, meta)
		},
	}
	closeReason, err = bridge.Relay(session.reader, session.initial)
	return err
}

func openProtectRTSPSession(cfg StreamConfig, timeout time.Duration, sourceURL string) (*protectRTSPSession, error) {
	endpoint, err := sdk.ParseRTSPEndpoint(sourceURL, cfg.Username, cfg.Password)
	if err != nil {
		return nil, err
	}

	conn, err := sdk.DialRTSPTransport(endpoint, timeout, cfg.InsecureSkipVerify)
	if err != nil {
		return nil, err
	}

	initial, teardown, err := camerartsp.Play(conn, timeout, endpoint, endpoint.RequestURI)
	if err != nil {
		_ = conn.Close()
		return nil, err
	}
	return &protectRTSPSession{reader: conn, initial: initial, teardown: teardown}, nil
}
