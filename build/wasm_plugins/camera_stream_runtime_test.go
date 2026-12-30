package main

import (
	"bytes"
	"encoding/binary"
	"net"
	"slices"
	"testing"
	"time"
)

// syntheticRTP is one RTP packet in an RTSP interleaved frame.
func syntheticRTP(sequence uint16, frame uint32, marker bool, payload []byte) []byte {
	data := []byte{'$', 0, 0, 0, 0x80, 96, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1}
	if marker {
		data[5] |= 0x80
	}
	binary.BigEndian.PutUint16(data[2:4], uint16(12+len(payload)))
	binary.BigEndian.PutUint16(data[6:8], sequence)
	binary.BigEndian.PutUint32(data[8:12], frame*3000)
	return append(data, payload...)
}

// readLimitedConn also splits RTSP headers and SDP across reads.
type readLimitedConn struct{ net.Conn }

func (c readLimitedConn) Read(buf []byte) (int, error) {
	return c.Conn.Read(buf[:min(len(buf), 7)])
}

// The recorder finds missing video only through a skipped chunk number, so each
// camera plugin must skip one where its camera lost packets and nowhere else,
// however TCP cuts the stream.
func TestCameraPluginsSkipAChunkNumberWhereverVideoIsMissing(t *testing.T) {
	const sdp = "v=0\r\nm=video 0 RTP/AVP 96\r\na=rtpmap:96 H264/90000\r\na=control:trackID=0\r\n"

	// Sequence wrap, interleaved RTCP, repeated packets and empty RTP do
	// not lose video. Frame 3 is lost whole and frame 5 loses a fragment.
	malformed := syntheticRTP(12, 8, true, nil)
	malformed[4] |= 0x10 // claims an RTP header extension that isn't present
	packets := [][]byte{
		// Joining on a trailing slice must not create a partial first frame.
		syntheticRTP(65534, 0, true, []byte{0x41, 0x26, 0}),
		syntheticRTP(65535, 1, true, []byte{0x65, 0x88, 1}),
		{'$', 1, 0, 4, 0x80, 0xc8, 0, 0},
		syntheticRTP(0, 2, false, []byte{0x5C, 0x81, 0x9A, 2}),
		syntheticRTP(0, 2, false, []byte{0x5C, 0x81, 0x9A, 2}),
		syntheticRTP(1, 2, false, nil),
		syntheticRTP(2, 2, false, nil),
		syntheticRTP(3, 2, false, []byte{0x5C, 0x01, 3}),
		syntheticRTP(4, 2, true, []byte{0x5C, 0x41, 4}),
		syntheticRTP(6, 4, true, []byte{0x41, 0x9A, 5}),
		syntheticRTP(7, 5, false, []byte{0x5C, 0x81, 0x9A, 6}),
		syntheticRTP(9, 5, true, []byte{0x5C, 0x41, 7}),
		syntheticRTP(10, 6, true, []byte{0x65, 0x88, 8}),
		syntheticRTP(11, 7, true, []byte{0x41, 0x9A, 9}),
		malformed,
		// The next picture starts with an aggregate, then a clean slice.
		syntheticRTP(13, 9, false, []byte{0x78, 0, 3, 0x67, 0x42, 0xC0}),
		syntheticRTP(14, 9, true, []byte{0x65, 0x88, 10}),
		// A second slice cannot start a complete picture after loss.
		syntheticRTP(16, 10, true, []byte{0x41, 0x26, 11}),
		syntheticRTP(17, 11, true, []byte{0x41, 0x9A, 12}),
		// The timestamp advances before the end of the previous picture.
		syntheticRTP(18, 12, false, []byte{0x41, 0x9A, 13}),
		syntheticRTP(19, 13, true, []byte{0x65, 0x88, 14}),
	}
	want := []struct {
		frame    int64
		payload  []byte
		keyframe bool
		gap      bool
	}{
		{frame: 1, payload: []byte{0, 0, 0, 1, 0x65, 0x88, 1}, keyframe: true},
		{frame: 2, payload: []byte{0, 0, 0, 1, 0x41, 0x9A, 2, 3, 4}},
		{frame: 4, payload: []byte{0, 0, 0, 1, 0x41, 0x9A, 5}, gap: true},
		{frame: 6, payload: []byte{0, 0, 0, 1, 0x65, 0x88, 8}, keyframe: true, gap: true},
		{frame: 7, payload: []byte{0, 0, 0, 1, 0x41, 0x9A, 9}},
		{frame: 9, payload: []byte{0, 0, 0, 1, 0x67, 0x42, 0xC0, 0, 0, 0, 1, 0x65, 0x88, 10}, keyframe: true, gap: true},
		{frame: 11, payload: []byte{0, 0, 0, 1, 0x41, 0x9A, 12}, gap: true},
		{frame: 13, payload: []byte{0, 0, 0, 1, 0x65, 0x88, 14}, keyframe: true, gap: true},
	}
	stream := slices.Concat(packets...)

	for _, plugin := range []string{"axis_camera", "onvif_camera", "rtsp_camera", "unifi_protect_camera"} {
		wasm := loadBuiltWasm(t, plugin+".wasm")
		for _, delivery := range []struct {
			name         string
			writes       [][]byte
			splitControl bool
		}{
			{"one packet per read", append([][]byte{nil}, packets...), false},
			{"all packets with the PLAY response", [][]byte{stream}, false},
			{"packets split across reads", slices.Collect(slices.Chunk(stream, 7)), false},
			{"split control and media", [][]byte{stream}, true},
		} {
			t.Run(plugin+"/"+delivery.name, func(t *testing.T) {
				host := &wasmHost{
					config: []byte(`{"host":"192.0.2.10","relay":{"source_url":"rtsp://192.0.2.10:554/synthetic"}}`),
					// Only the AXIS plugin asks the camera who it is before it streams.
					httpEnvelope: func(*testing.T, wasmHTTPRequest) wasmHTTPEnvelopeResponse {
						return wasmHTTPEnvelopeResponse{Status: 200, Body: []byte(`{"data":{"propertyList":{"ProdNbr":"SYNTHETIC"}}}`)}
					},
					tcpDial: func(*testing.T, string, uint16, time.Duration) (net.Conn, int32) {
						client, server := net.Pipe()
						go servePipeRTSP(server, sdp, delivery.writes)
						if delivery.splitControl {
							return readLimitedConn{client}, 0
						}
						return client, 0
					},
				}
				host.run(t, wasm, "stream_camera")

				if len(host.media) != len(want) {
					t.Fatalf("got %d chunks, want %d: %+v", len(host.media), len(want), host.media)
				}
				var previous uint64
				for i, chunk := range host.media {
					if chunk.PTS != want[i].frame*3000 || !bytes.Equal(chunk.Payload, want[i].payload) || chunk.Keyframe != want[i].keyframe {
						t.Fatalf("chunk %d = %+v, want frame %d with payload %x", i, chunk, want[i].frame, want[i].payload)
					}
					if step := chunk.Sequence - previous; chunk.Sequence <= previous || (step > 1) != want[i].gap {
						t.Fatalf("frame %d is number %d after %d, want a gap: %v", want[i].frame, chunk.Sequence, previous, want[i].gap)
					}
					previous = chunk.Sequence
				}
			})
		}
	}
}
