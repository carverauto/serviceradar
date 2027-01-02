package main

import (
	"bytes"
	"crypto/rand"
	"errors"
	"io"
	"net/http"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/carverauto/serviceradar-sdk-go/v2/sdk"
)

var errAbortedZeroLoop = errors.New("aborted infinite zero-read loop")

type fakeSIPTransport struct {
	mu      sync.Mutex
	chunks  [][]byte
	sent    [][]byte
	closed  bool
	onClose func()
}

func (f *fakeSIPTransport) Send(data []byte, _ time.Duration) error {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.sent = append(f.sent, append([]byte(nil), data...))
	return nil
}

func (f *fakeSIPTransport) Recv(buf []byte, _ time.Duration) (int, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	if len(f.chunks) == 0 {
		return 0, io.EOF
	}
	n := copy(buf, f.chunks[0])
	if n < len(f.chunks[0]) {
		f.chunks[0] = f.chunks[0][n:]
	} else {
		f.chunks = f.chunks[1:]
	}
	return n, nil
}

func (f *fakeSIPTransport) Close() error {
	f.closed = true
	if f.onClose != nil {
		f.onClose()
	}
	return nil
}

func TestDigestChallengeAndAuthorization(t *testing.T) {
	t.Run("RFC 2617 Section 3.5 published vector", func(t *testing.T) {
		chal, err := parseDigestChallenge(`Digest realm="testrealm@host.com", qop="auth,auth-int", nonce="dcd98b7102dd2f0e8b11d0f600bfb0c093", opaque="5ccc069c403ebaf9f0171e9517f40e41"`)
		if err != nil {
			t.Fatalf("parseDigestChallenge failed: %v", err)
		}
		got, resp := buildDigestAuthorization(chal, "Mufasa", "Circle Of Life", "GET", "/dir/index.html", "0a4f113b")
		const rfc2617Want = "6629fae49393a05397450978507c4ef1"
		if resp != rfc2617Want {
			t.Fatalf("RFC 2617 digest response = %q, want %q", resp, rfc2617Want)
		}
		for _, want := range []string{
			`username="Mufasa"`,
			`realm="testrealm@host.com"`,
			`nonce="dcd98b7102dd2f0e8b11d0f600bfb0c093"`,
			`uri="/dir/index.html"`,
			`response="` + rfc2617Want + `"`,
			`opaque="5ccc069c403ebaf9f0171e9517f40e41"`,
			`qop=auth, nc=00000001, cnonce="0a4f113b"`,
		} {
			if !strings.Contains(got, want) {
				t.Fatalf("authorization %q missing %q", got, want)
			}
		}
	})

	t.Run("qop auth with escaped quotes and backslashes across realm, nonce, and opaque", func(t *testing.T) {
		chal, err := parseDigestChallenge(`Digest realm="corp\\pbx \"edge\"", nonce="n\\1\"a", opaque="op\\9\"z", algorithm=MD5, qop="auth, auth-int"`)
		if err != nil {
			t.Fatalf("parseDigestChallenge failed: %v", err)
		}
		if chal.Realm != `corp\pbx "edge"` || chal.Nonce != `n\1"a` || chal.Opaque != `op\9"z` {
			t.Fatalf("unexpected decoded challenge fields: %+v", chal)
		}
		got, resp := buildDigestAuthorization(chal, "probe", "secret-val", "OPTIONS", "sip:192.0.2.10:5060", "cnonce01")
		const wantResp = "3ff5af8d8f27aea15c6dcffeb94d31a7"
		if resp != wantResp {
			t.Fatalf("digest response = %q, want %q", resp, wantResp)
		}
		for _, want := range []string{
			`username="probe"`,
			`realm="corp\\pbx \"edge\""`,
			`nonce="n\\1\"a"`,
			`opaque="op\\9\"z"`,
			`response="` + wantResp + `"`,
			`qop=auth, nc=00000001, cnonce="cnonce01"`,
		} {
			if !strings.Contains(got, want) {
				t.Fatalf("authorization %q missing %q", got, want)
			}
		}
	})

	t.Run("legacy without qop", func(t *testing.T) {
		chal, err := parseDigestChallenge(`Digest realm="pbx.example.com", nonce="legacy1"`)
		if err != nil {
			t.Fatalf("parseDigestChallenge failed: %v", err)
		}
		got, resp := buildDigestAuthorization(chal, "u1", "p1", "OPTIONS", "sip:pbx.example.com:5060", "unused")
		const wantResp = "4b22a7fa87f4558eed46069a7525f720"
		if resp != wantResp || !strings.Contains(got, `response="`+wantResp+`"`) || strings.Contains(got, "qop=auth") {
			t.Fatalf("unexpected legacy digest header: %q (resp=%q)", got, resp)
		}
	})

	t.Run("rejects malformed or unsupported challenges", func(t *testing.T) {
		for _, hdr := range []string{
			"Basic realm=pbx",
			`Digest realm="unterminated`,
			`Digest realm="a"`,
			`Digest realm="a", nonce="n", algorithm=SHA-256`,
			`Digest realm="a", nonce="n", qop="auth-int"`,
			`Digest realm="a", nonce="n", qop=""`,
		} {
			if _, err := parseDigestChallenge(hdr); err == nil {
				t.Fatalf("expected error for %q", hdr)
			}
		}
	})
}

type singleMessageWSTransport struct {
	msg []byte
	got bool
}

func (s *singleMessageWSTransport) Send([]byte, time.Duration) error { return nil }
func (s *singleMessageWSTransport) Close() error                     { return nil }
func (s *singleMessageWSTransport) Recv(buf []byte, _ time.Duration) (int, error) {
	if s.got {
		return 0, io.EOF
	}
	if len(s.msg) > len(buf) {
		return 0, errors.New("websocket: read limit exceeded")
	}
	s.got = true
	return copy(buf, s.msg), nil
}

func TestSendAndReadSIPFraming(t *testing.T) {
	tr := &fakeSIPTransport{
		chunks: [][]byte{
			[]byte("SIP/2.0 100 Trying\r\nContent-Length: 0\r\n\r\n"),
			[]byte("SIP/2.0 401 Unauthorized\r\nWWW-Authenticate: Digest "),
			[]byte("realm=\"pbx.example.com\", nonce=\"abc\"\r\nl: 5\r\n\r\nHELLO"),
			[]byte("SIP/2.0 200 OK\r\nServer: Asterisk PBX 20.0\r\nContent-Length: 0\r\n\r\n"),
		},
	}
	deadline := time.Now().Add(time.Second)
	first, err := sendAndReadSIP(tr, []byte("REQ1"), deadline, time.Now)
	if err != nil {
		t.Fatalf("first sendAndReadSIP failed: %v", err)
	}
	if first.StatusCode != http.StatusUnauthorized || first.ContentLength != 5 {
		t.Fatalf("unexpected first SIP response: %+v", first)
	}
	second, err := sendAndReadSIP(tr, []byte("REQ2"), deadline, time.Now)
	if err != nil || second.StatusCode != http.StatusOK || second.Headers["server"] != "Asterisk PBX 20.0" {
		t.Fatalf("unexpected second SIP response (err=%v): %+v", err, second)
	}

	t.Run("accepts >4 KiB and exact 64 KiB single-frame WSS responses and rejects >64 KiB", func(t *testing.T) {
		hdrPrefix := "SIP/2.0 200 OK\r\nServer: Asterisk-Large/22\r\nX-Pad: "
		hdrSuffix := "\r\nContent-Length: 0\r\n\r\n"

		msg5K := []byte(hdrPrefix + strings.Repeat("a", 5120) + hdrSuffix)
		resp5K, err := sendAndReadSIP(&singleMessageWSTransport{msg: msg5K}, []byte("REQ"), deadline, time.Now)
		if err != nil || resp5K.StatusCode != http.StatusOK || resp5K.Headers["server"] != "Asterisk-Large/22" {
			t.Fatalf("5 KiB response failed: resp=%+v err=%v", resp5K, err)
		}

		exactPad := maxSIPResponseBytes - len(hdrPrefix) - len(hdrSuffix)
		msg64K := []byte(hdrPrefix + strings.Repeat("b", exactPad) + hdrSuffix)
		if len(msg64K) != maxSIPResponseBytes {
			t.Fatalf("expected exact %d byte message, got %d", maxSIPResponseBytes, len(msg64K))
		}
		resp64K, err := sendAndReadSIP(&singleMessageWSTransport{msg: msg64K}, []byte("REQ"), deadline, time.Now)
		if err != nil || resp64K.StatusCode != http.StatusOK {
			t.Fatalf("exact 64 KiB response failed: resp=%+v err=%v", resp64K, err)
		}

		msgOver := append(append([]byte(nil), msg64K...), 'x')
		if _, err := sendAndReadSIP(&singleMessageWSTransport{msg: msgOver}, []byte("REQ"), deadline, time.Now); err == nil {
			t.Fatal("expected error for >64 KiB response")
		}
	})

	for _, malformed := range []string{
		"HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n",
		"SIP/2.0bad 200 OK\r\nContent-Length: 0\r\n\r\n",
		"SIP/2.0 0200 OK\r\nContent-Length: 0\r\n\r\n",
		"SIP/2.0 +200 OK\r\nContent-Length: 0\r\n\r\n",
		"SIP/2.0 200 OK\r\nContent-Length: -1\r\n\r\n",
	} {
		trBad := &fakeSIPTransport{chunks: [][]byte{[]byte(malformed)}}
		if _, err := sendAndReadSIP(trBad, []byte("REQ"), deadline, time.Now); !errors.Is(err, errSIPMalformed) {
			t.Fatalf("expected errSIPMalformed for %q, got %v", malformed, err)
		}
	}
}

func sipHeaderValue(req, name string) string {
	for _, line := range strings.Split(strings.ReplaceAll(req, "\r\n", "\n"), "\n") {
		if k, v, ok := strings.Cut(line, ":"); ok && strings.EqualFold(strings.TrimSpace(k), name) {
			return strings.TrimSpace(v)
		}
	}
	return ""
}

func sipViaBranch(req string) string {
	via := sipHeaderValue(req, "via")
	if _, after, ok := strings.Cut(via, "branch="); ok {
		b, _, _ := strings.Cut(after, ";")
		return strings.TrimSpace(b)
	}
	return ""
}

func assertDigestRetryHeaders(t *testing.T, firstReq, retryReq, wantUser, wantRealm, wantNonce, wantURI string) {
	t.Helper()
	callID1, callID2 := sipHeaderValue(firstReq, "call-id"), sipHeaderValue(retryReq, "call-id")
	branch1, branch2 := sipViaBranch(firstReq), sipViaBranch(retryReq)
	if callID1 == "" || callID1 != callID2 {
		t.Fatalf("Call-ID mismatch across retry: first=%q retry=%q", callID1, callID2)
	}
	if branch1 == "" || branch2 == "" || branch1 == branch2 {
		t.Fatalf("expected distinct Via branches across retry: b1=%q b2=%q", branch1, branch2)
	}
	if sipHeaderValue(firstReq, "cseq") != "1 OPTIONS" || sipHeaderValue(retryReq, "cseq") != "2 OPTIONS" {
		t.Fatalf("unexpected CSeq progression: first=%q retry=%q", sipHeaderValue(firstReq, "cseq"), sipHeaderValue(retryReq, "cseq"))
	}
	auth := sipHeaderValue(retryReq, "authorization")
	for _, want := range []string{
		`Digest `,
		`username="` + wantUser + `"`,
		`realm="` + wantRealm + `"`,
		`nonce="` + wantNonce + `"`,
		`uri="` + wantURI + `"`,
		`qop=auth`,
		`nc=00000001`,
		`cnonce="`,
		`response="`,
	} {
		if !strings.Contains(auth, want) {
			t.Fatalf("retry Authorization %q missing %q", auth, want)
		}
	}
}

func TestSIPTCPProbe(t *testing.T) {
	const challenge401 = "SIP/2.0 401 Unauthorized\r\nServer: Asterisk-Test/20\r\nWWW-Authenticate: Digest realm=\"pbx.example.com\", nonce=\"srvnonce\", qop=\"auth\"\r\nContent-Length: 0\r\n\r\n"

	t.Run("unauthenticated 401 respects allow_unauthorized_sip", func(t *testing.T) {
		deps := probeDeps{
			tcpDial: func(string, uint16, time.Duration) (sipTransport, error) {
				return &fakeSIPTransport{chunks: [][]byte{[]byte(challenge401)}}, nil
			},
			now: time.Now,
		}
		outWarn := runSingleCheck("sip_tcp", Config{Host: "192.0.2.10", SIPPort: 5060}, time.Now().Add(time.Second), deps)
		if outWarn.Status != string(sdk.StatusWarning) || outWarn.SIPStatus != 401 {
			t.Fatalf("expected WARNING 401, got %+v", outWarn)
		}
		outOK := runSingleCheck("sip_tcp", Config{Host: "192.0.2.10", SIPPort: 5060, AllowUnauthorizedSIP: true}, time.Now().Add(time.Second), deps)
		if outOK.Status != string(sdk.StatusOK) || outOK.SIPStatus != 401 {
			t.Fatalf("expected OK 401, got %+v", outOK)
		}
	})

	t.Run("digest retry sends expected headers and rejected retry returns CRITICAL", func(t *testing.T) {
		trOK := &fakeSIPTransport{
			chunks: [][]byte{
				[]byte(challenge401),
				[]byte("SIP/2.0 200 OK\r\nServer: Asterisk-Test/20\r\nAllow: OPTIONS, INVITE\r\nSupported: timer\r\nContent-Length: 0\r\n\r\n"),
			},
		}
		deps := probeDeps{
			tcpDial: func(string, uint16, time.Duration) (sipTransport, error) { return trOK, nil },
			now:     time.Now,
		}
		out := runSingleCheck("sip_tcp", Config{Host: "192.0.2.10", SIPPort: 5060, Username: "monuser", Password: rand.Text()}, time.Now().Add(time.Second), deps)
		if out.Status != string(sdk.StatusOK) || out.SIPStatus != 200 || out.Allow != "OPTIONS, INVITE" || out.Supported != "timer" || !trOK.closed {
			t.Fatalf("expected OK 200 with SIP headers and closed transport, got %+v closed=%v", out, trOK.closed)
		}
		if len(trOK.sent) != 2 {
			t.Fatalf("expected 2 SIP requests (initial + Digest retry), got %d", len(trOK.sent))
		}
		assertDigestRetryHeaders(t, string(trOK.sent[0]), string(trOK.sent[1]), "monuser", "pbx.example.com", "srvnonce", "sip:192.0.2.10:5060")

		trReject := &fakeSIPTransport{
			chunks: [][]byte{
				[]byte(challenge401),
				[]byte("SIP/2.0 401 Unauthorized\r\nContent-Length: 0\r\n\r\n"),
			},
		}
		deps.tcpDial = func(string, uint16, time.Duration) (sipTransport, error) { return trReject, nil }
		bad := runSingleCheck("sip_tcp", Config{Host: "192.0.2.10", SIPPort: 5060, Username: "monuser", Password: rand.Text()}, time.Now().Add(time.Second), deps)
		if bad.Status != string(sdk.StatusCritical) || bad.SIPStatus != 401 {
			t.Fatalf("expected CRITICAL 401, got %+v", bad)
		}
	})
}

func TestSIPWSSProbe(t *testing.T) {
	var seenReq sdk.WebSocketDialRequest
	tr := &fakeSIPTransport{
		chunks: [][]byte{
			[]byte("SIP/2.0 407 Proxy Authentication Required\r\nProxy-Authenticate: Digest realm=\"wss.example.com\", nonce=\"wn1\"\r\nContent-Length: 0\r\n\r\n"),
			[]byte("SIP/2.0 200 OK\r\nUser-Agent: Asterisk-WSS/21\r\nContent-Length: 0\r\n\r\n"),
		},
	}
	deps := probeDeps{
		wsDial: func(req sdk.WebSocketDialRequest, _ time.Duration) (sipTransport, error) {
			seenReq = req
			return tr, nil
		},
		now: time.Now,
	}
	cfg := Config{Host: "pbx01.example.com", WSSPort: 8089, WSSPath: "/ws", Username: "wsuser", Password: rand.Text(), InsecureSkipVerify: true}
	out := runSingleCheck("sip_wss", cfg, time.Now().Add(time.Second), deps)
	if out.Status != string(sdk.StatusOK) || out.SIPStatus != 200 || out.Server != "Asterisk-WSS/21" {
		t.Fatalf("expected OK 200 on WSS, got %+v", out)
	}
	if seenReq.URL != "wss://pbx01.example.com:8089/ws" || seenReq.Headers["Sec-WebSocket-Protocol"] != "sip" || !seenReq.InsecureSkipVerify {
		t.Fatalf("unexpected WebSocket dial request: %+v", seenReq)
	}
	if len(tr.sent) != 2 || !bytes.Contains(tr.sent[0], []byte("From: <sip:wsuser@serviceradar.invalid>;tag=sr-")) || !bytes.Contains(tr.sent[1], []byte("Proxy-Authorization: Digest ")) || !tr.closed {
		t.Fatalf("expected From user and Proxy-Authorization retry and closed transport, sent=%d closed=%v", len(tr.sent), tr.closed)
	}

	tr503 := &fakeSIPTransport{chunks: [][]byte{[]byte("SIP/2.0 503 Unavailable\r\nContent-Length: 0\r\n\r\n")}}
	deps.wsDial = func(sdk.WebSocketDialRequest, time.Duration) (sipTransport, error) { return tr503, nil }
	out503 := runSingleCheck("sip_wss", cfg, time.Now().Add(time.Second), deps)
	if out503.Status != string(sdk.StatusCritical) || out503.SIPStatus != 503 {
		t.Fatalf("expected CRITICAL 503, got %+v", out503)
	}
}

func TestBuildSIPOptionsFromUser(t *testing.T) {
	reqUser := buildSIPOptionsRequest("WSS", "pbx01.example.com", 8089, 1, "pbx-probe_1", "z9hG4bK-1", "cid1", "sr-1", "")
	if !strings.Contains(reqUser, "From: <sip:pbx-probe_1@serviceradar.invalid>;tag=sr-1\r\n") {
		t.Fatalf("expected configured username in From URI, got:\n%s", reqUser)
	}

	reqEmpty := buildSIPOptionsRequest("WSS", "pbx01.example.com", 8089, 1, "", "z9hG4bK-1", "cid1", "sr-1", "")
	if !strings.Contains(reqEmpty, "From: <sip:serviceradar@serviceradar.invalid>;tag=sr-1\r\n") {
		t.Fatalf("expected serviceradar fallback in From URI, got:\n%s", reqEmpty)
	}

	for _, badUser := range []string{"probe\r\nX-Inject: evil", "probe<sip:x>", "probe@other.example", "bad user"} {
		req := buildSIPOptionsRequest("TCP", "pbx01.example.com", 5060, 1, badUser, "z9hG4bK-1", "cid1", "sr-1", "")
		if !strings.Contains(req, "From: <sip:serviceradar@serviceradar.invalid>;tag=sr-1\r\n") || strings.Contains(req, "X-Inject") {
			t.Fatalf("unsafe username %q was not safely neutralized:\n%s", badUser, req)
		}
	}
}

type eofZeroReadTransport struct {
	chunk     []byte
	sentChunk bool
	zeroReads int
}

func (e *eofZeroReadTransport) Send([]byte, time.Duration) error { return nil }
func (e *eofZeroReadTransport) Close() error                     { return nil }
func (e *eofZeroReadTransport) Recv(buf []byte, _ time.Duration) (int, error) {
	if !e.sentChunk && len(e.chunk) > 0 {
		e.sentChunk = true
		return copy(buf, e.chunk), nil
	}
	e.zeroReads++
	if e.zeroReads > 5 {
		return 0, errAbortedZeroLoop
	}
	return 0, nil
}

func TestSIPRegressionDefects(t *testing.T) {
	t.Run("sendAndReadSIP exits promptly on zero-byte TCP EOF instead of spinning", func(t *testing.T) {
		tr := &eofZeroReadTransport{chunk: []byte("SIP/2.0 200 OK\r\nServer: Partial\r\n")}
		_, err := sendAndReadSIP(tr, []byte("REQ"), time.Now().Add(time.Second), time.Now)
		if err == nil {
			t.Fatal("expected error on truncated SIP response followed by EOF")
		}
		if tr.zeroReads > 1 {
			t.Fatalf("sendAndReadSIP spun on (0, nil) EOF reads: zeroReads=%d err=%v", tr.zeroReads, err)
		}
	})

	t.Run("folded headers and multiple WWW-Authenticate headers resolve Digest auth", func(t *testing.T) {
		for name, tc := range map[string]struct {
			resp      string
			wantNonce string
		}{
			"folded header": {
				resp:      "SIP/2.0 401 Unauthorized\r\nWWW-Authenticate: Digest realm=\"pbx.example.com\",\r\n nonce=\"folded-1\",\r\n\tqop=\"auth,auth-int\"\r\nL: 0\r\n\r\n",
				wantNonce: "folded-1",
			},
			"Bearer then Digest": {
				resp:      "SIP/2.0 401 Unauthorized\r\nWWW-Authenticate: Bearer realm=\"pbx.example.com\"\r\nWWW-Authenticate: Digest realm=\"pbx.example.com\", nonce=\"multi-1\", qop=\"auth\"\r\nContent-Length: 0\r\n\r\n",
				wantNonce: "multi-1",
			},
			"SHA-256 then MD5": {
				resp:      "SIP/2.0 401 Unauthorized\r\nWWW-Authenticate: Digest realm=\"pbx.example.com\", nonce=\"sha-1\", algorithm=SHA-256, qop=\"auth\"\r\nWWW-Authenticate: Digest realm=\"pbx.example.com\", nonce=\"md5-1\", algorithm=MD5, qop=\"auth\"\r\nContent-Length: 0\r\n\r\n",
				wantNonce: "md5-1",
			},
		} {
			t.Run(name, func(t *testing.T) {
				tr := &fakeSIPTransport{
					chunks: [][]byte{
						[]byte(tc.resp),
						[]byte("SIP/2.0 200 OK\r\nContent-Length: 0\r\n\r\n"),
					},
				}
				deps := probeDeps{
					tcpDial: func(string, uint16, time.Duration) (sipTransport, error) { return tr, nil },
					now:     time.Now,
				}
				out := runSingleCheck("sip_tcp", Config{Host: "192.0.2.10", SIPPort: 5060, Username: "probeuser", Password: rand.Text()}, time.Now().Add(time.Second), deps)
				if out.Status != string(sdk.StatusOK) || out.SIPStatus != 200 || len(tr.sent) != 2 {
					t.Fatalf("%s failed: out=%+v sent=%d", name, out, len(tr.sent))
				}
				assertDigestRetryHeaders(t, string(tr.sent[0]), string(tr.sent[1]), "probeuser", "pbx.example.com", tc.wantNonce, "sip:192.0.2.10:5060")
			})
		}
	})

	t.Run("stepTimeout clamps sub-millisecond remaining budget to 1ms", func(t *testing.T) {
		now := time.Unix(1700000000, 0).UTC()
		d, err := stepTimeout(now, now.Add(100*time.Microsecond))
		if err != nil || d != time.Millisecond {
			t.Fatalf("stepTimeout(100us) = (%v, %v), want (1ms, nil)", d, err)
		}
		if _, err := stepTimeout(now, now); !errors.Is(err, errBudgetExhausted) {
			t.Fatalf("stepTimeout(0) err = %v, want errBudgetExhausted", err)
		}
	})
}
