package main

import (
	"strings"
	"time"

	"github.com/carverauto/serviceradar-sdk-go/v2/sdk"
)

func resolveStreamSourceURL(cfg StreamConfig, timeout time.Duration, do httpDoFunc) (string, error) {
	if strings.TrimSpace(cfg.Relay.SourceURL) != "" {
		return injectURLCredentials(cfg.Relay.SourceURL, cfg.Username, cfg.Password), nil
	}

	targets, err := cfg.resolveTargets()
	if err != nil {
		return "", err
	}
	target := targets[0]
	_, mediaURL, _, profiles, err := queryTargetONVIF(do, target, timeout)
	if err != nil {
		return "", err
	}
	if len(profiles) == 0 {
		return "", errSourceNotFound
	}
	uri, err := getStreamURIForProfile(do, target, mediaURL, profiles[0].Token, timeout)
	if err != nil {
		return "", err
	}
	return injectURLCredentials(uri, target.Username, target.Password), nil
}

func streamONVIFCamera(cfg StreamConfig, timeout time.Duration) error {
	sourceURL, err := resolveStreamSourceURL(cfg, timeout, sdk.HTTP.Do)
	if err != nil {
		return err
	}

	endpoint, err := sdk.ParseRTSPEndpoint(sourceURL, cfg.Username, cfg.Password)
	if err != nil {
		return err
	}

	conn, err := sdk.DialRTSPTransport(endpoint, timeout, cfg.InsecureSkipVerify)
	if err != nil {
		return err
	}
	defer func() { _ = conn.Close() }()

	client := sdk.NewRTSPClient(conn, timeout, endpoint)
	client.Endpoint.RequestURI = endpoint.BaseURL + endpoint.RequestURI
	closeReason := "rtsp stream closed"
	defer func() {
		_ = client.Teardown()
	}()

	if _, err := client.DoRequest("OPTIONS", client.Endpoint.RequestURI, nil); err != nil {
		return err
	}

	describe, err := client.DoRequest("DESCRIBE", client.Endpoint.RequestURI, map[string]string{
		"Accept": "application/sdp",
	})
	if err != nil {
		return err
	}

	track, err := sdk.ParseH264TrackFromSDP(endpoint, describe.Body)
	if err != nil {
		return err
	}

	setup, err := client.DoRequest("SETUP", track.ControlURL, map[string]string{
		"Transport": "RTP/AVP/TCP;unicast;interleaved=0-1",
	})
	if err != nil {
		return err
	}

	session := sdk.ParseSessionHeader(setup.Headers["session"])
	if session == "" {
		return sdk.ErrRTSPNoSession
	}
	client.Session = session

	play, err := client.DoRequest("PLAY", client.Endpoint.RequestURI, nil)
	if err != nil {
		return err
	}

	stream, err := sdk.OpenCameraMediaStream(sdk.CameraMediaOpenRequest{
		TrackID:       "video",
		Codec:         "h264",
		PayloadFormat: "annexb",
	})
	if err != nil {
		return err
	}
	defer func() { _ = stream.Close(closeReason) }()

	depacketizer := &sdk.RTSPH264Depacketizer{}
	buf := make([]byte, 4+65535)
	pending := buf[:0]
	if play.ContentLength == 0 {
		pending = append(pending, play.Body...)
	}
	idleReads := 0
	lastHeartbeat := time.Now()
	var sequence uint64

	for {
		frame, err := sdk.ParseInterleavedFrame(pending)
		if err != nil {
			if len(pending) > 0 && pending[0] != '$' {
				return err
			}
			copy(buf, pending)
			pending = buf[:len(pending)]
			n, readErr := conn.Read(buf[len(pending):], 1500*time.Millisecond)
			if readErr == nil && n > 0 {
				pending = buf[:len(pending)+n]
				idleReads = 0
				continue
			}
			idleReads++
			if idleReads >= 5 {
				closeReason = "rtsp stream idle"
				return errRTSPStreamIdle
			}
			if time.Since(lastHeartbeat) >= time.Second {
				if err := stream.Heartbeat(sdk.CameraMediaHeartbeat{
					Sequence:      sequence,
					TimestampUnix: time.Now().Unix(),
				}); err != nil {
					closeReason = "rtsp heartbeat failed"
					return err
				}
				lastHeartbeat = time.Now()
			}
			continue
		}
		pending = pending[4+len(frame.Payload):]
		if frame.Channel != 0 {
			continue
		}

		packet, marker, timestamp, err := sdk.ParseRTPPacket(frame.Payload)
		if err != nil {
			continue
		}

		accessUnit, keyframe, complete, err := depacketizer.Push(packet, marker, timestamp)
		if err != nil || !complete || len(accessUnit) == 0 {
			continue
		}

		sequence++
		if err := stream.Write(sdk.CameraMediaChunkMetadata{
			TrackID:       "video",
			Sequence:      sequence,
			PTS:           int64(timestamp),
			DTS:           int64(timestamp),
			Keyframe:      keyframe,
			Codec:         "h264",
			PayloadFormat: "annexb",
		}, accessUnit); err != nil {
			closeReason = "rtsp media write failed"
			return err
		}

		if time.Since(lastHeartbeat) >= time.Second {
			if err := stream.Heartbeat(sdk.CameraMediaHeartbeat{
				Sequence:      sequence,
				TimestampUnix: time.Now().Unix(),
			}); err != nil {
				closeReason = "rtsp heartbeat failed"
				return err
			}
			lastHeartbeat = time.Now()
		}
	}
}
