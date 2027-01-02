package main

import (
	"bytes"
	"context"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"net/http"
	"strconv"
	"strings"
	"time"

	"github.com/carverauto/serviceradar-sdk-go/v2/sdk"
)

type probeOutcome struct {
	Check              string   `json:"check"`
	Transport          string   `json:"transport,omitempty"`
	Status             string   `json:"status"`
	Summary            string   `json:"summary"`
	RTTMS              float64  `json:"rtt_ms,omitempty"`
	HasRTT, Up, degrad bool     `json:"-"`
	secrets            []string `json:"-"`
	SIPStatus          int      `json:"sip_status,omitempty"`
	Server             string   `json:"server,omitempty"`
	Allow              string   `json:"allow,omitempty"`
	Supported          string   `json:"supported,omitempty"`
	ARIVersion         string   `json:"ari_version,omitempty"`
	Endpoints          *int     `json:"endpoints_total,omitempty"`
	Online             *int     `json:"endpoints_online,omitempty"`
	PromSamples        int      `json:"prometheus_samples,omitempty"`
	PromChannels       *float64 `json:"prometheus_channels,omitempty"`
	PromEndpoints      *float64 `json:"prometheus_endpoints,omitempty"`
}
type sipTransport interface {
	Send([]byte, time.Duration) error
	Recv([]byte, time.Duration) (int, error)
	Close() error
}
type tcpSIPConn struct{ *sdk.TCPConn }
type probeDeps struct {
	tcpDial func(string, uint16, time.Duration) (sipTransport, error)
	wsDial  func(sdk.WebSocketDialRequest, time.Duration) (sipTransport, error)
	httpDo  func(sdk.HTTPRequest) (*sdk.HTTPResponse, error)
	now     func() time.Time
}

func (c tcpSIPConn) Recv(b []byte, t time.Duration) (int, error) { return c.Read(b, t) }
func (c tcpSIPConn) Send(d []byte, t time.Duration) error {
	n, err := c.Write(d, t)
	if err == nil && n < len(d) {
		err = io.ErrShortWrite
	}
	return err
}
func defaultProbeDeps() probeDeps {
	return probeDeps{
		tcpDial: func(h string, p uint16, t time.Duration) (sipTransport, error) {
			c, e := sdk.TCPDialContext(context.Background(), h, p, t)
			return tcpSIPConn{c}, e
		},
		wsDial: func(r sdk.WebSocketDialRequest, t time.Duration) (sipTransport, error) {
			return sdk.WebSocketDialRequestContext(context.Background(), r, t)
		},
		httpDo: func(r sdk.HTTPRequest) (*sdk.HTTPResponse, error) { return sdk.HTTP.DoContext(context.Background(), r) },
		now:    time.Now,
	}
}
func stepTimeout(now, deadline time.Time) (time.Duration, error) {
	if r := deadline.Sub(now); r > 0 {
		return max(r, time.Millisecond), nil
	}
	return 0, errBudgetExhausted
}
func runSingleCheck(check string, cfg Config, deadline time.Time, deps probeDeps) probeOutcome {
	if check == checkARI || check == checkPrometheus {
		return runHTTPProbe(check, cfg, deadline, deps)
	}
	out, port, start, tr := probeOutcome{Check: check, Transport: "TCP"}, cfg.SIPPort, deps.now(), sipTransport(nil)
	step, err := stepTimeout(start, deadline)
	if check == "sip_wss" {
		out.Transport, port = "WSS", cfg.WSSPort
		if err == nil {
			tr, err = deps.wsDial(sdk.WebSocketDialRequest{URL: "wss://" + net.JoinHostPort(cfg.Host, strconv.Itoa(port)) + cfg.WSSPath, Headers: map[string]string{"Sec-WebSocket-Protocol": "sip"}, InsecureSkipVerify: cfg.InsecureSkipVerify}, step)
		}
	} else if err == nil {
		tr, err = deps.tcpDial(cfg.Host, uint16(port), step)
	}
	if err != nil {
		return done(out, sdk.StatusCritical, "%s connect failed: %v", check, err)
	}
	defer func() { _ = tr.Close() }()
	callID, tag, hasCreds := randomHex(8), "sr-"+randomHex(4), cfg.Username != "" && cfg.Password != ""
	resp, err := sendAndReadSIP(tr, []byte(buildSIPOptionsRequest(out.Transport, cfg.Host, port, 1, cfg.Username, "z9hG4bK-sr-"+randomHex(6), callID, tag, "")), deadline, deps.now)
	if err == nil && (resp.StatusCode == http.StatusUnauthorized || resp.StatusCode == http.StatusProxyAuthRequired) && hasCreds {
		hName, chals := "Authorization", resp.WWWAuth
		if resp.StatusCode == http.StatusProxyAuthRequired {
			hName, chals = "Proxy-Authorization", resp.ProxyAuth
		}
		err = errDigestChallenge
		for _, h := range chals {
			if ch, ce := parseDigestChallenge(h); ce == nil {
				authVal, digestResp := buildDigestAuthorization(ch, cfg.Username, cfg.Password, "OPTIONS", "sip:"+net.JoinHostPort(strings.TrimSpace(cfg.Host), strconv.Itoa(port)), randomHex(6))
				out.secrets = append(out.secrets, hName+": "+authVal, authVal, digestResp)
				resp, err = sendAndReadSIP(tr, []byte(buildSIPOptionsRequest(out.Transport, cfg.Host, port, 2, cfg.Username, "z9hG4bK-sr-"+randomHex(6), callID, tag, hName+": "+authVal+"\r\n")), deadline, deps.now)
				break
			} else if ce == errDigestAlgo {
				err = errDigestAlgo
			}
		}
	}
	if err != nil {
		return done(out, sdk.StatusCritical, "%s SIP OPTIONS failed: %v", check, err)
	}
	out.SIPStatus, out.Allow, out.Supported = resp.StatusCode, resp.Headers["allow"], resp.Headers["supported"]
	out.Server, out.RTTMS, out.HasRTT = firstNonEmpty(resp.Headers["server"], resp.Headers["user-agent"]), float64(deps.now().Sub(start).Microseconds())/1000.0, true
	authChal := resp.StatusCode == http.StatusUnauthorized || resp.StatusCode == http.StatusProxyAuthRequired
	if out.Up = resp.StatusCode == http.StatusOK || (authChal && !hasCreds); resp.StatusCode == http.StatusOK || (authChal && !hasCreds && cfg.AllowUnauthorizedSIP) {
		return done(out, sdk.StatusOK, "%s SIP %d in %.1fms", check, resp.StatusCode, out.RTTMS)
	} else if authChal && !hasCreds {
		return done(out, sdk.StatusWarning, "%s SIP signaling reachable; Digest auth required (%d)", check, resp.StatusCode)
	} else if authChal || resp.StatusCode == http.StatusForbidden {
		return done(out, sdk.StatusCritical, "%s SIP Digest authentication rejected (%d)", check, resp.StatusCode)
	}
	return done(out, sdk.StatusCritical, "%s unexpected SIP status %d %s", check, resp.StatusCode, resp.Reason)
}
func sendAndReadSIP(tr sipTransport, req []byte, deadline time.Time, now func() time.Time) (sipResponse, error) {
	if step, err := stepTimeout(now(), deadline); err != nil {
		return sipResponse{}, err
	} else if err := tr.Send(req, step); err != nil {
		return sipResponse{}, err
	}
	for acc, chunk := []byte(nil), make([]byte, maxSIPResponseBytes); ; {
		if idx, sep := bytes.Index(acc, []byte("\r\n\r\n")), 4; idx >= 0 || func() bool { idx, sep = bytes.Index(acc, []byte("\n\n")), 2; return idx >= 0 }() {
			resp, pErr := parseSIPResponse(acc[:idx+sep])
			if pErr != nil || resp.ContentLength < 0 || idx+sep+resp.ContentLength > maxSIPResponseBytes {
				return sipResponse{}, errSIPMalformed
			}
			if len(acc) >= idx+sep+resp.ContentLength {
				if acc = acc[idx+sep+resp.ContentLength:]; resp.StatusCode >= 200 {
					return resp, nil
				}
				continue
			}
		}
		if rem := maxSIPResponseBytes - len(acc); rem <= 0 {
			return sipResponse{}, errSIPMalformed
		} else if step, err := stepTimeout(now(), deadline); err != nil {
			return sipResponse{}, err
		} else if n, rErr := tr.Recv(chunk[:rem], step); n > 0 {
			acc = append(acc, chunk[:n]...)
		} else if rErr != nil {
			return sipResponse{}, rErr
		} else {
			return sipResponse{}, errSIPMalformed
		}
	}
}
func runHTTPProbe(check string, cfg Config, deadline time.Time, deps probeDeps) probeOutcome {
	base := "https://" + net.JoinHostPort(cfg.Host, strconv.Itoa(cfg.WSSPort))
	out, target, headers := probeOutcome{Check: check, Transport: "HTTP"}, firstNonEmpty(cfg.PrometheusURL, base+"/metrics"), map[string]string(nil)
	if check == checkARI {
		target, headers = strings.TrimRight(firstNonEmpty(cfg.ARIBaseURL, base), "/")+"/ari/asterisk/info", map[string]string{"Accept": "application/json"}
		if u, p := strings.TrimSpace(cfg.ARIUsername), cfg.ARIPassword; u != "" || p != "" {
			headers["Authorization"] = "Basic " + base64.StdEncoding.EncodeToString([]byte(u+":"+p))
		}
	}
	getOK := func(label, u string) ([]byte, bool) {
		step, err := stepTimeout(deps.now(), deadline)
		start, resp := deps.now(), (*sdk.HTTPResponse)(nil)
		if err == nil {
			resp, err = deps.httpDo(sdk.HTTPRequest{Method: http.MethodGet, URL: u, Headers: headers, ResponseMode: sdk.ResponseModeEnvelope, TimeoutMS: int(step.Milliseconds()), InsecureSkipVerify: cfg.InsecureSkipVerify})
		}
		if err != nil || resp == nil {
			out = done(out, sdk.StatusCritical, "%s request failed: %v", label, err)
		} else if out.RTTMS, out.HasRTT = out.RTTMS+float64(deps.now().Sub(start).Microseconds())/1000.0, true; resp.Status != http.StatusOK {
			out.degrad = resp.Status == http.StatusForbidden || resp.Status == http.StatusServiceUnavailable
			out = done(out, sdk.StatusCritical, "%s returned HTTP %d", label, resp.Status)
		} else {
			return resp.Body, true
		}
		return nil, false
	}
	var info struct{ System struct{ Version string } }
	var eps []struct{ State string }
	if body, ok := getOK(check, target); !ok {
		return out
	} else if check == checkPrometheus {
		return parsePrometheusOutcome(out, body)
	} else if json.Unmarshal(body, &info) != nil || strings.TrimSpace(info.System.Version) == "" {
		return done(out, sdk.StatusCritical, "ari info invalid or missing system.version")
	} else if epBody, ok := getOK("ari endpoints", strings.TrimSuffix(target, "/asterisk/info")+"/endpoints"); !ok {
		return out
	} else if json.Unmarshal(epBody, &eps) != nil || eps == nil {
		return done(out, sdk.StatusCritical, "ari endpoints invalid JSON")
	}
	online := 0
	for _, ep := range eps {
		if st := strings.ToLower(strings.TrimSpace(ep.State)); st == "online" {
			online++
		} else if st != "offline" && st != "unknown" {
			return done(out, sdk.StatusCritical, "ari endpoints invalid state")
		}
	}
	total := len(eps)
	out.Up, out.ARIVersion, out.Endpoints, out.Online = true, strings.TrimSpace(info.System.Version), &total, &online
	return done(out, sdk.StatusOK, "ari HTTP 200 (version=%s, endpoints=%d/%d online)", out.ARIVersion, online, total)
}
func parsePrometheusOutcome(out probeOutcome, body []byte) probeOutcome {
	ident := func(s string, c bool) bool {
		return s != "" && (s[0] < '0' || s[0] > '9') && strings.IndexFunc(s, func(r rune) bool {
			return (r < 'a' || r > 'z') && (r < 'A' || r > 'Z') && (r < '0' || r > '9') && r != '_' && (!c || r != ':')
		}) < 0
	}
	samples, nCh, nEp, ch, ep := 0, 0, 0, 0.0, 0.0
	for _, raw := range strings.Split(string(body), "\n") {
		if line := strings.Trim(raw, " \t\r"); line != "" && line[0] != '#' {
			name, rest, ok := "", "", false
			if o, c := strings.IndexByte(line, '{'), strings.LastIndexByte(line, '}'); o >= 0 {
				name, rest, ok = strings.TrimRight(line[:o], " \t"), line[min(len(line), c+1):], c > o && c+1 < len(line) && (line[c+1] == ' ' || line[c+1] == '\t')
				for s, seen := strings.Trim(line[o+1:max(o+1, c)], " \t"), map[string]bool{}; ok && s != ""; {
					k, v, eq := strings.Cut(s, "=")
					k, v = strings.TrimRight(k, " \t"), strings.TrimLeft(v, " \t")
					q, qErr := strconv.QuotedPrefix(v)
					if ok = eq && ident(k, false) && !seen[k] && strings.HasPrefix(q, `"`) && qErr == nil; ok {
						seen[k], s = true, strings.TrimLeft(v[len(q):], " \t")
						ok, s = s == "" || s[0] == ',', strings.TrimLeft(strings.TrimPrefix(s, ","), " \t")
					}
				}
			} else if sp := strings.IndexAny(line, " \t"); sp > 0 {
				name, rest, ok = line[:sp], line[sp:], true
			}
			f, val, err := strings.Fields(rest), 0.0, error(errSIPMalformed)
			if ok && ident(name, true) && (len(f) == 1 || len(f) == 2) && !strings.ContainsAny(f[0], "_xXpP") {
				if val, err = strconv.ParseFloat(f[0], 64); err == nil && len(f) == 2 {
					_, err = strconv.ParseInt(f[1], 10, 64)
				}
			}
			if err != nil {
				return done(out, sdk.StatusCritical, "prometheus invalid exposition")
			}
			if samples++; name == "asterisk_channels_count" && val-val == 0 {
				ch, nCh = ch+val, nCh+1
			} else if name == "asterisk_endpoints_count" && val-val == 0 {
				ep, nEp = ep+val, nEp+1
			}
		}
	}
	if samples == 0 {
		return done(out, sdk.StatusCritical, "prometheus returned no samples")
	}
	out.Up, out.PromSamples = true, samples
	s := fmt.Sprintf("prometheus HTTP 200 (%d samples", samples)
	if nCh > 0 {
		out.PromChannels, s = &ch, s+fmt.Sprintf(", channels=%g", ch)
	}
	if nEp > 0 {
		out.PromEndpoints, s = &ep, s+fmt.Sprintf(", endpoints=%g", ep)
	}
	return done(out, sdk.StatusOK, "%s)", s)
}
func done(out probeOutcome, st sdk.Status, f string, a ...any) probeOutcome {
	out.Status, out.Summary = string(st), fmt.Sprintf(f, a...)
	return out
}
