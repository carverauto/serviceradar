package camerartsp

import (
	"bytes"
	"io"
	"time"

	"github.com/carverauto/serviceradar-sdk-go/v2/sdk"
)

// Play negotiates one H.264 track on channel zero. Keep the SDP endpoint
// separate from the request target, which some cameras require to be absolute.
// The first media bytes may share the last TCP read with the PLAY response.
func Play(conn sdk.RTSPTransport, timeout time.Duration, endpoint sdk.RTSPEndpoint, uri string) ([]byte, func() error, error) {
	transport := &responseTransport{RTSPTransport: conn}
	client := sdk.NewRTSPClient(transport, timeout, endpoint)
	client.Endpoint.RequestURI = uri
	if _, err := client.DoRequest("OPTIONS", uri, nil); err != nil {
		return nil, nil, err
	}
	describe, err := client.DoRequest("DESCRIBE", uri, map[string]string{"Accept": "application/sdp"})
	if err != nil {
		return nil, nil, err
	}
	track, err := sdk.ParseH264TrackFromSDP(endpoint, describe.Body)
	if err != nil {
		return nil, nil, err
	}
	setup, err := client.DoRequest("SETUP", track.ControlURL, map[string]string{
		"Transport": "RTP/AVP/TCP;unicast;interleaved=0-1",
	})
	if err != nil {
		return nil, nil, err
	}
	client.Session = sdk.ParseSessionHeader(setup.Headers["session"])
	if client.Session == "" {
		return nil, nil, sdk.ErrRTSPNoSession
	}
	if _, err := client.DoRequest("PLAY", uri, nil); err != nil {
		_ = client.Teardown()
		return nil, nil, err
	}
	return transport.extra, client.Teardown, nil
}

// The SDK asks for a whole response in a single Read. TCP can split both
// headers and SDP. Fill the SDK's bounded response buffer until the declared
// body ends, keeping any following interleaved bytes for Relay.
type responseTransport struct {
	sdk.RTSPTransport
	extra []byte
}

func (c *responseTransport) Read(buf []byte, timeout time.Duration) (int, error) {
	c.extra = nil
	deadline := time.Now().Add(timeout)
	used, want := 0, 0
	for used < len(buf) {
		n, err := c.RTSPTransport.Read(buf[used:], timeout)
		start := max(0, used-3)
		used += n
		if want == 0 {
			if i := bytes.Index(buf[start:used], []byte("\r\n\r\n")); i >= 0 {
				head := start + i + 4
				response, parseErr := sdk.ParseRTSPResponse(buf[:head])
				if parseErr != nil {
					return 0, parseErr
				}
				if response.ContentLength < 0 || response.ContentLength > len(buf)-head {
					return 0, sdk.ErrRTSPBadResponse
				}
				want = head + response.ContentLength
			}
		}
		if want > 0 && used >= want {
			if used > want {
				c.extra = buf[want:used]
			}
			return want, nil
		}
		if err != nil {
			return 0, err
		}
		if n == 0 {
			return 0, io.ErrUnexpectedEOF
		}
		if timeout > 0 {
			timeout = time.Until(deadline)
			if timeout <= 0 {
				return 0, sdk.ErrRTSPBadResponse
			}
		}
	}
	return 0, sdk.ErrRTSPBadResponse
}
