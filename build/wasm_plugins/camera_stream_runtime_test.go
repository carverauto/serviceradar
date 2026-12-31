package main

import (
	"bytes"
	"encoding/binary"
	"io"
	"net"
	"os"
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

func syntheticPaddedRTP(sequence uint16, frame uint32, marker bool, payload []byte, paddingLen byte) []byte {
	padded := make([]byte, len(payload)+int(paddingLen))
	copy(padded, payload)
	padded[len(padded)-1] = paddingLen
	pkt := syntheticRTP(sequence, frame, marker, padded)
	pkt[4] |= 0x20
	return pkt
}

// readLimitedConn also splits RTSP headers and SDP across reads.
type readLimitedConn struct{ net.Conn }

func (c readLimitedConn) Read(buf []byte) (int, error) {
	return c.Conn.Read(buf[:min(len(buf), 7)])
}

type timeoutAfterEOFConn struct {
	net.Conn
	timeouts int
}

func (c *timeoutAfterEOFConn) Read(buf []byte) (int, error) {
	n, err := c.Conn.Read(buf)
	if err == io.EOF {
		c.timeouts++
		return 0, os.ErrDeadlineExceeded
	}
	return n, err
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
		// Joining on an empty packet or trailing slice must not lose the next intact frame.
		syntheticRTP(65533, 0, false, nil),
		syntheticRTP(65534, 0, true, []byte{0x41, 0x26, 0}),
		syntheticRTP(65535, 1, true, []byte{0x65, 0x88, 1}),
		{'$', 1, 0, 4, 0x80, 0xc8, 0, 0},
		syntheticRTP(0, 2, false, []byte{0x5C, 0x81, 0x9A, 2}),
		syntheticRTP(0, 2, false, []byte{0x5C, 0x81, 0x9A, 2}),
		// A delayed duplicate from before wrap must not interrupt the FU-A.
		syntheticRTP(65535, 1, true, []byte{0x65, 0x88, 1}),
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
		// Mismatched FU-A continuation NAL type must be discarded, not promoted to keyframe.
		syntheticRTP(20, 14, false, []byte{0x5C, 0x81, 0x9A, 15}),
		syntheticRTP(21, 14, true, []byte{0x5C, 0x45, 16}),
		// Empty packet at timestamp 15 after damage must not drop the intact first slice at 15.
		syntheticRTP(22, 15, false, nil),
		syntheticRTP(23, 15, true, []byte{0x41, 0x9A, 17}),
		// Mismatched FU-A indicator bits (NRI) must be discarded.
		syntheticRTP(24, 16, false, []byte{0x5C, 0x81, 0x9A, 18}),
		syntheticRTP(25, 16, true, []byte{0x7C, 0x41, 19}),
		// Padding-only packet at timestamp 17 after loss must not drop the intact first slice at 17.
		syntheticPaddedRTP(27, 17, false, nil, 3),
		syntheticRTP(28, 17, true, []byte{0x65, 0x88, 20}),
		// A real gap precedes 100. Replaying 100 after 101 must not create another.
		syntheticRTP(100, 18, true, []byte{0x65, 0x88, 21}),
		syntheticRTP(101, 19, true, []byte{0x41, 0x9A, 22}),
		syntheticRTP(100, 18, true, []byte{0x65, 0x88, 21}),
		syntheticRTP(102, 20, true, []byte{0x78, 0, 2, 0x67, 0x42, 0, 3, 0x65, 0x88, 23}),
		// The forbidden bit corrupts a single NAL or even a matching pair of fragments.
		syntheticRTP(103, 21, true, []byte{0xC1, 0x9A, 1}),
		syntheticRTP(104, 22, true, []byte{0x41, 0x9A, 24}),
		syntheticRTP(105, 23, false, []byte{0xDC, 0x81, 0x9A}),
		syntheticRTP(106, 23, true, []byte{0xDC, 0x41, 1}),
		syntheticRTP(107, 24, true, []byte{0x41, 0x9A, 25}),
		// Reject a corrupt STAP-A indicator or a forbidden bit in a later NAL.
		syntheticRTP(108, 25, true, []byte{0xF8, 0, 3, 0x65, 0x88, 1}),
		syntheticRTP(109, 26, true, []byte{0x41, 0x9A, 26}),
		syntheticRTP(110, 27, true, []byte{0x78, 0, 2, 0x67, 0x42, 0, 3, 0xE5, 0x88, 1}),
		syntheticRTP(111, 28, true, []byte{0x41, 0x9A, 27}),
		// A dangling length byte or nested FU-A invalidates the entire aggregate.
		syntheticRTP(112, 29, true, []byte{0x78, 0, 3, 0x65, 0x88, 1, 0}),
		syntheticRTP(113, 30, true, []byte{0x41, 0x9A, 28}),
		syntheticRTP(114, 31, true, []byte{0x78, 0, 2, 0x67, 0x42, 0, 3, 0x7C, 0x85, 0x88}),
		syntheticRTP(115, 32, true, []byte{0x41, 0x9A, 29}),
		syntheticRTP(116, 33, true, []byte{0x78, 0, 2, 0x67, 0x42, 0, 1, 0x65}),
		syntheticRTP(117, 34, true, []byte{0x41, 0x9A, 30}),
		syntheticRTP(118, 35, true, []byte{0x65}),
		syntheticRTP(119, 36, true, []byte{0x41, 0x9A, 31}),
		syntheticRTP(120, 37, false, []byte{0x67, 0x42}),
		syntheticRTP(121, 37, true, []byte{0x65}),
		syntheticRTP(122, 38, true, []byte{0x78, 0, 3, 0x65, 0x88, 32, 0, 1, 0x0A}),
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
		{frame: 15, payload: []byte{0, 0, 0, 1, 0x41, 0x9A, 17}, gap: true},
		{frame: 17, payload: []byte{0, 0, 0, 1, 0x65, 0x88, 20}, keyframe: true, gap: true},
		{frame: 18, payload: []byte{0, 0, 0, 1, 0x65, 0x88, 21}, keyframe: true, gap: true},
		{frame: 19, payload: []byte{0, 0, 0, 1, 0x41, 0x9A, 22}},
		{frame: 20, payload: []byte{0, 0, 0, 1, 0x67, 0x42, 0, 0, 0, 1, 0x65, 0x88, 23}, keyframe: true},
		{frame: 22, payload: []byte{0, 0, 0, 1, 0x41, 0x9A, 24}, gap: true},
		{frame: 24, payload: []byte{0, 0, 0, 1, 0x41, 0x9A, 25}, gap: true},
		{frame: 26, payload: []byte{0, 0, 0, 1, 0x41, 0x9A, 26}, gap: true},
		{frame: 28, payload: []byte{0, 0, 0, 1, 0x41, 0x9A, 27}, gap: true},
		{frame: 30, payload: []byte{0, 0, 0, 1, 0x41, 0x9A, 28}, gap: true},
		{frame: 32, payload: []byte{0, 0, 0, 1, 0x41, 0x9A, 29}, gap: true},
		{frame: 34, payload: []byte{0, 0, 0, 1, 0x41, 0x9A, 30}, gap: true},
		{frame: 36, payload: []byte{0, 0, 0, 1, 0x41, 0x9A, 31}, gap: true},
		{frame: 38, payload: []byte{0, 0, 0, 1, 0x65, 0x88, 32, 0, 0, 0, 1, 0x0A}, keyframe: true, gap: true},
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

				if !host.mediaClosed || host.mediaCloseReason != "rtsp stream closed" {
					t.Fatalf("close = (%v, %q), want (true, %q)", host.mediaClosed, host.mediaCloseReason, "rtsp stream closed")
				}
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

func TestCameraPluginsHandleJoinOnEmptyPacketTruncatedEOFAndIdle(t *testing.T) {
	const sdp = "v=0\r\nm=video 0 RTP/AVP 96\r\na=rtpmap:96 H264/90000\r\na=control:trackID=0\r\n"

	for _, plugin := range []string{"axis_camera", "onvif_camera", "rtsp_camera", "unifi_protect_camera"} {
		wasm := loadBuiltWasm(t, plugin+".wasm")

		t.Run(plugin+"/join on empty packet preserves first frame", func(t *testing.T) {
			writes := [][]byte{
				slices.Concat(
					syntheticRTP(10, 1, false, nil),
					syntheticRTP(11, 1, true, []byte{0x65, 0x88, 1}),
				),
			}
			host := &wasmHost{
				config: []byte(`{"host":"192.0.2.10","relay":{"source_url":"rtsp://192.0.2.10:554/synthetic"}}`),
				httpEnvelope: func(*testing.T, wasmHTTPRequest) wasmHTTPEnvelopeResponse {
					return wasmHTTPEnvelopeResponse{Status: 200, Body: []byte(`{"data":{"propertyList":{"ProdNbr":"SYNTHETIC"}}}`)}
				},
				tcpDial: func(*testing.T, string, uint16, time.Duration) (net.Conn, int32) {
					client, server := net.Pipe()
					go servePipeRTSP(server, sdp, writes)
					return client, 0
				},
			}
			host.run(t, wasm, "stream_camera")
			if !host.mediaClosed || host.mediaCloseReason != "rtsp stream closed" {
				t.Fatalf("close = (%v, %q), want (true, %q)", host.mediaClosed, host.mediaCloseReason, "rtsp stream closed")
			}
			if len(host.media) != 1 || host.media[0].Sequence != 1 || !host.media[0].Keyframe {
				t.Fatalf("media = %+v, want single keyframe sequence 1", host.media)
			}
		})

		t.Run(plugin+"/truncated interleaved frame at EOF", func(t *testing.T) {
			truncated := []byte{'$', 0, 0, 20, 0x80, 96}
			writes := [][]byte{
				slices.Concat(
					syntheticRTP(1, 1, true, []byte{0x65, 0x88, 1}),
					truncated,
				),
			}
			host := &wasmHost{
				config: []byte(`{"host":"192.0.2.10","relay":{"source_url":"rtsp://192.0.2.10:554/synthetic"}}`),
				httpEnvelope: func(*testing.T, wasmHTTPRequest) wasmHTTPEnvelopeResponse {
					return wasmHTTPEnvelopeResponse{Status: 200, Body: []byte(`{"data":{"propertyList":{"ProdNbr":"SYNTHETIC"}}}`)}
				},
				tcpDial: func(*testing.T, string, uint16, time.Duration) (net.Conn, int32) {
					client, server := net.Pipe()
					go servePipeRTSP(server, sdp, writes)
					return client, 0
				},
			}
			host.run(t, wasm, "stream_camera")
			if !host.mediaClosed || host.mediaCloseReason != "rtsp stream truncated" {
				t.Fatalf("close = (%v, %q), want (true, %q)", host.mediaClosed, host.mediaCloseReason, "rtsp stream truncated")
			}
			if len(host.media) != 1 || host.media[0].Sequence != 1 {
				t.Fatalf("media = %+v, want complete frame before truncation", host.media)
			}
		})

		t.Run(plugin+"/read timeouts exhaust idle budget", func(t *testing.T) {
			writes := [][]byte{syntheticRTP(1, 1, true, []byte{0x65, 0x88, 1})}
			var wrapped *timeoutAfterEOFConn
			host := &wasmHost{
				config: []byte(`{"host":"192.0.2.10","relay":{"source_url":"rtsp://192.0.2.10:554/synthetic"}}`),
				httpEnvelope: func(*testing.T, wasmHTTPRequest) wasmHTTPEnvelopeResponse {
					return wasmHTTPEnvelopeResponse{Status: 200, Body: []byte(`{"data":{"propertyList":{"ProdNbr":"SYNTHETIC"}}}`)}
				},
				tcpDial: func(*testing.T, string, uint16, time.Duration) (net.Conn, int32) {
					client, server := net.Pipe()
					go servePipeRTSP(server, sdp, writes)
					wrapped = &timeoutAfterEOFConn{Conn: client}
					return wrapped, 0
				},
			}
			host.run(t, wasm, "stream_camera")
			if !host.mediaClosed || host.mediaCloseReason != "rtsp stream idle" {
				t.Fatalf("close = (%v, %q), want (true, %q)", host.mediaClosed, host.mediaCloseReason, "rtsp stream idle")
			}
			if wrapped == nil || wrapped.timeouts != 5 {
				t.Fatalf("timeouts = %v, want 5", wrapped)
			}
			if len(host.media) != 1 || host.media[0].Sequence != 1 {
				t.Fatalf("media = %+v, want complete frame before idle", host.media)
			}
		})
	}
}
