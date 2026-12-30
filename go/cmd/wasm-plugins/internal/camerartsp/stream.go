package camerartsp

import (
	"encoding/binary"
	"time"

	"github.com/carverauto/serviceradar-sdk-go/v2/sdk"
)

// Bridge forwards the negotiated video channel to the plugin's media session.
type Bridge struct {
	Write     func(sdk.CameraMediaChunkMetadata, []byte) error
	Heartbeat func(sdk.CameraMediaHeartbeat) error
	Now       func() time.Time
	IdleError error
}

type reader interface {
	Read([]byte, time.Duration) (int, error)
}

// Relay preserves bytes read with PLAY and handles any number of complete
// frames per TCP read. The returned reason is sent to camera_media_close.
func (b Bridge) Relay(conn reader, initial []byte) (string, error) {
	// Interleaved header followed by the maximum unsigned 16-bit length.
	buf := make([]byte, 4+65535)
	pending := buf[:0]
	pending = append(pending, initial...)
	var video receiver
	idle := 0
	last := b.Now()
	for {
		if len(pending) > 0 && pending[0] != '$' {
			return "invalid interleaved frame", sdk.ErrRTSPBadInterleaved
		}
		size := 4
		if len(pending) >= 4 {
			size += int(binary.BigEndian.Uint16(pending[2:4]))
		}
		if len(pending) < size {
			// Compact only the unread suffix. Consume any bytes returned
			// alongside an error before observing EOF or another timeout.
			copy(buf, pending)
			n, _ := conn.Read(buf[len(pending):], 1500*time.Millisecond)
			pending = buf[:len(pending)+n]
			if n > 0 {
				idle = 0
				continue
			}
			idle++
			if idle >= 5 {
				return "rtsp stream idle", b.IdleError
			}
		} else {
			frame := pending[:size]
			pending = pending[size:]
			if frame[1] != 0 { // Only channel zero carries video, not RTCP.
				continue
			}
			meta, data := video.receive(frame[4:])
			if data == nil {
				continue
			}
			if err := b.Write(meta, data); err != nil {
				return "rtsp media write failed", err
			}
		}

		if now := b.Now(); now.Sub(last) >= time.Second {
			if err := b.Heartbeat(sdk.CameraMediaHeartbeat{
				Sequence: video.sequence, TimestampUnix: now.Unix(),
			}); err != nil {
				return "rtsp heartbeat failed", err
			}
			last = now
		}
	}
}
