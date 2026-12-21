package main

import (
	"context"
	"crypto/md5"
	"crypto/sha256"
	"encoding/hex"
	"fmt"
	"hash"
	"net/http"
	"net/url"
	"strings"
	"time"

	"github.com/carverauto/serviceradar-sdk-go/v2/sdk"
)

type digestChallenge struct {
	realm     string
	nonce     string
	opaque    string
	qop       string
	algorithm string
	stale     bool
	nc        uint32
}

// axisHTTPClient wraps sdk.CameraHTTPClient to support both HTTP Basic and
// RFC 7616 / RFC 2617 HTTP Digest authentication (MD5 and SHA-256) as required
// by modern AXIS OS (10/11/12) VAPIX endpoints.
type axisHTTPClient struct {
	base               *sdk.CameraHTTPClient
	username           string
	password           string
	insecureSkipVerify bool
	digest             *digestChallenge
	cnonceSeq          uint64
}

func newAxisHTTPClient(cfg Config, fallbackTimeout time.Duration) (*axisHTTPClient, error) {
	httpCfg := cfg.CameraPluginConfig
	httpCfg.Host = axisHTTPBaseHost(cfg)

	base, err := sdk.NewCameraHTTPClient(httpCfg, fallbackTimeout)
	if err != nil {
		return nil, err
	}

	return &axisHTTPClient{
		base:               base,
		username:           cfg.Username,
		password:           cfg.Password,
		insecureSkipVerify: cfg.InsecureSkipVerify,
	}, nil
}

func (c *axisHTTPClient) BaseURL() string {
	if c == nil || c.base == nil {
		return ""
	}
	return c.base.BaseURL
}

func (c *axisHTTPClient) Timeout() time.Duration {
	if c == nil || c.base == nil {
		return 10 * time.Second
	}
	return c.base.Timeout
}

func (c *axisHTTPClient) HasCredentials() bool {
	return c != nil && (c.username != "" || c.password != "")
}

func (c *axisHTTPClient) UsedDigestAuth() bool {
	return c != nil && c.digest != nil
}

func (c *axisHTTPClient) GetContext(ctx context.Context, path string) (*sdk.HTTPResponse, error) {
	return c.DoContext(ctx, sdk.HTTPRequest{
		Method: http.MethodGet,
		URL:    c.base.URL(path),
	})
}

func (c *axisHTTPClient) PostJSONContext(ctx context.Context, path string, body []byte) (*sdk.HTTPResponse, error) {
	return c.DoContext(ctx, sdk.HTTPRequest{
		Method: http.MethodPost,
		URL:    c.base.URL(path),
		Headers: map[string]string{
			"Content-Type": "application/json",
		},
		Body: body,
	})
}

func (c *axisHTTPClient) DoContext(ctx context.Context, req sdk.HTTPRequest) (*sdk.HTTPResponse, error) {
	if c == nil || c.base == nil {
		return nil, fmt.Errorf("axis http client is not initialized")
	}

	method := strings.ToUpper(strings.TrimSpace(req.Method))
	if method == "" {
		method = http.MethodGet
	}
	req.Method = method
	if req.URL == "" {
		req.URL = c.base.BaseURL
	}
	if c.HasCredentials() && req.ResponseMode == "" {
		// Envelope mode preserves WWW-Authenticate so we can answer Digest challenges.
		req.ResponseMode = sdk.ResponseModeEnvelope
	}

	if c.HasCredentials() && c.digest != nil {
		if header, ok := c.buildDigestHeader(method, req.URL); ok {
			req = cloneRequestWithAuth(req, header)
		}
	}

	resp, err := c.base.DoContext(ctx, req)
	if err != nil {
		return nil, err
	}
	if resp.Status != http.StatusUnauthorized || !c.HasCredentials() {
		return resp, nil
	}

	challenge, ok := parseDigestChallenge(resp.Header("WWW-Authenticate"))
	if !ok {
		return resp, nil
	}
	c.digest = challenge

	header, ok := c.buildDigestHeader(method, req.URL)
	if !ok {
		return resp, nil
	}
	retryReq := cloneRequestWithAuth(req, header)
	return c.base.DoContext(ctx, retryReq)
}

// BuildWebSocketAuthHeader produces an Authorization header for the AXIS VAPIX
// WebSocket handshake. When credentials are configured it reuses a cached
// Digest challenge (or fetches one via a lightweight HTTP probe to the same
// path), falling back to Basic auth only when no Digest challenge is offered.
func (c *axisHTTPClient) BuildWebSocketAuthHeader(ctx context.Context, wsPath string) string {
	if c == nil || !c.HasCredentials() {
		return ""
	}
	if c.digest == nil {
		resp, err := c.base.DoContext(ctx, sdk.HTTPRequest{
			Method:       http.MethodGet,
			URL:          c.base.URL(wsPath),
			ResponseMode: sdk.ResponseModeEnvelope,
		})
		if err == nil && resp != nil {
			if challenge, ok := parseDigestChallenge(resp.Header("WWW-Authenticate")); ok {
				c.digest = challenge
			}
		}
	}
	if c.digest != nil {
		if header, ok := c.buildDigestHeader(http.MethodGet, c.base.URL(wsPath)); ok {
			return header
		}
	}
	return c.base.AuthHeader
}

func cloneRequestWithAuth(req sdk.HTTPRequest, authHeader string) sdk.HTTPRequest {
	cloned := req
	headers := make(map[string]string, len(req.Headers)+1)
	for k, v := range req.Headers {
		headers[k] = v
	}
	headers["Authorization"] = authHeader
	cloned.Headers = headers
	return cloned
}

func (c *axisHTTPClient) nextCNonce() string {
	c.cnonceSeq++
	seed := fmt.Sprintf("%d:%d", time.Now().UnixNano(), c.cnonceSeq)
	sum := sha256.Sum256([]byte(seed))
	return hex.EncodeToString(sum[:8])
}

func (c *axisHTTPClient) buildDigestHeader(method, rawURL string) (string, bool) {
	if c == nil || c.digest == nil {
		return "", false
	}
	uri := digestRequestURI(rawURL)
	if uri == "" {
		return "", false
	}

	ch := c.digest
	hashFn, sess, normalizedAlg, ok := digestHasher(ch.algorithm)
	if !ok {
		return "", false
	}

	ha1 := digestHash(hashFn, c.username+":"+ch.realm+":"+c.password)
	cnonce := ""
	qop := selectDigestQOP(ch.qop)
	ncHex := ""

	if sess || qop != "" {
		ch.nc++
		ncHex = fmt.Sprintf("%08x", ch.nc)
		cnonce = c.nextCNonce()
	}
	if sess {
		ha1 = digestHash(hashFn, ha1+":"+ch.nonce+":"+cnonce)
	}

	ha2 := digestHash(hashFn, strings.ToUpper(method)+":"+uri)

	var response string
	if qop != "" {
		response = digestHash(hashFn, ha1+":"+ch.nonce+":"+ncHex+":"+cnonce+":"+qop+":"+ha2)
	} else {
		response = digestHash(hashFn, ha1+":"+ch.nonce+":"+ha2)
	}

	var b strings.Builder
	b.WriteString(`Digest username="`)
	b.WriteString(escapeDigestQuoted(c.username))
	b.WriteString(`", realm="`)
	b.WriteString(escapeDigestQuoted(ch.realm))
	b.WriteString(`", nonce="`)
	b.WriteString(escapeDigestQuoted(ch.nonce))
	b.WriteString(`", uri="`)
	b.WriteString(escapeDigestQuoted(uri))
	b.WriteString(`"`)
	if normalizedAlg != "" {
		b.WriteString(`, algorithm=`)
		b.WriteString(normalizedAlg)
	}
	if qop != "" {
		b.WriteString(`, qop=`)
		b.WriteString(qop)
		b.WriteString(`, nc=`)
		b.WriteString(ncHex)
		b.WriteString(`, cnonce="`)
		b.WriteString(cnonce)
		b.WriteString(`"`)
	}
	b.WriteString(`, response="`)
	b.WriteString(response)
	b.WriteString(`"`)
	if ch.opaque != "" {
		b.WriteString(`, opaque="`)
		b.WriteString(escapeDigestQuoted(ch.opaque))
		b.WriteString(`"`)
	}
	return b.String(), true
}

func digestRequestURI(rawURL string) string {
	parsed, err := url.Parse(strings.TrimSpace(rawURL))
	if err != nil {
		return ""
	}
	uri := parsed.RequestURI()
	if uri == "" {
		return "/"
	}
	return uri
}

func digestHasher(algorithm string) (func() hash.Hash, bool, string, bool) {
	alg := strings.ToUpper(strings.TrimSpace(algorithm))
	switch alg {
	case "", "MD5":
		return md5.New, false, "MD5", true
	case "MD5-SESS":
		return md5.New, true, "MD5-sess", true
	case "SHA-256", "SHA256":
		return sha256.New, false, "SHA-256", true
	case "SHA-256-SESS", "SHA256-SESS":
		return sha256.New, true, "SHA-256-sess", true
	default:
		return nil, false, "", false
	}
}

func digestHash(factory func() hash.Hash, value string) string {
	h := factory()
	_, _ = h.Write([]byte(value))
	return hex.EncodeToString(h.Sum(nil))
}

func selectDigestQOP(raw string) string {
	for _, token := range strings.Split(raw, ",") {
		if strings.EqualFold(strings.TrimSpace(token), "auth") {
			return "auth"
		}
	}
	return ""
}

func escapeDigestQuoted(value string) string {
	value = strings.ReplaceAll(value, `\`, `\\`)
	value = strings.ReplaceAll(value, `"`, `\"`)
	return value
}

// parseDigestChallenge extracts the strongest supported Digest challenge from
// a WWW-Authenticate header (which may contain multiple comma-joined challenges,
// e.g. both SHA-256 and MD5, or Basic and Digest).
func parseDigestChallenge(header string) (*digestChallenge, bool) {
	header = strings.TrimSpace(header)
	if header == "" {
		return nil, false
	}

	candidates := splitDigestChallenges(header)
	var best *digestChallenge
	bestRank := -1

	for _, candidate := range candidates {
		ch := parseSingleDigestParams(candidate)
		if ch.realm == "" || ch.nonce == "" {
			continue
		}
		_, _, normalized, ok := digestHasher(ch.algorithm)
		if !ok {
			continue
		}
		rank := 1
		if strings.HasPrefix(normalized, "SHA-256") {
			rank = 2
		}
		if rank > bestRank {
			best = ch
			bestRank = rank
		}
	}

	if best == nil {
		return nil, false
	}
	return best, true
}

func splitDigestChallenges(header string) []string {
	var out []string
	lower := strings.ToLower(header)
	i := 0
	inQuotes := false
	escaped := false

	for i < len(header) {
		ch := header[i]
		if inQuotes {
			if escaped {
				escaped = false
			} else if ch == '\\' {
				escaped = true
			} else if ch == '"' {
				inQuotes = false
			}
			i++
			continue
		}
		if ch == '"' {
			inQuotes = true
			i++
			continue
		}
		if strings.HasPrefix(lower[i:], "digest ") && (i == 0 || header[i-1] == ',' || header[i-1] == ' ' || header[i-1] == '\t') {
			start := i + len("digest ")
			end := findNextChallengeBoundary(header, start)
			out = append(out, strings.TrimSpace(header[start:end]))
			i = end
			continue
		}
		i++
	}
	return out
}

func findNextChallengeBoundary(header string, start int) int {
	inQuotes := false
	escaped := false
	for i := start; i < len(header); i++ {
		ch := header[i]
		if inQuotes {
			if escaped {
				escaped = false
			} else if ch == '\\' {
				escaped = true
			} else if ch == '"' {
				inQuotes = false
			}
			continue
		}
		if ch == '"' {
			inQuotes = true
			continue
		}
		if ch == ',' {
			rest := strings.TrimSpace(header[i+1:])
			lowerRest := strings.ToLower(rest)
			if strings.HasPrefix(lowerRest, "digest ") || strings.HasPrefix(lowerRest, "basic ") || strings.HasPrefix(lowerRest, "bearer ") {
				return i
			}
		}
	}
	return len(header)
}

func parseSingleDigestParams(raw string) *digestChallenge {
	ch := &digestChallenge{}
	i := 0
	for i < len(raw) {
		for i < len(raw) && (raw[i] == ' ' || raw[i] == '\t' || raw[i] == ',') {
			i++
		}
		if i >= len(raw) {
			break
		}
		keyStart := i
		for i < len(raw) && raw[i] != '=' && raw[i] != ',' {
			i++
		}
		key := strings.ToLower(strings.TrimSpace(raw[keyStart:i]))
		if i >= len(raw) || raw[i] != '=' {
			continue
		}
		i++ // skip '='
		for i < len(raw) && (raw[i] == ' ' || raw[i] == '\t') {
			i++
		}
		var val string
		if i < len(raw) && raw[i] == '"' {
			i++
			var sb strings.Builder
			for i < len(raw) {
				if raw[i] == '\\' && i+1 < len(raw) {
					sb.WriteByte(raw[i+1])
					i += 2
					continue
				}
				if raw[i] == '"' {
					i++
					break
				}
				sb.WriteByte(raw[i])
				i++
			}
			val = sb.String()
		} else {
			valStart := i
			for i < len(raw) && raw[i] != ',' {
				i++
			}
			val = strings.TrimSpace(raw[valStart:i])
		}

		switch key {
		case "realm":
			ch.realm = val
		case "nonce":
			ch.nonce = val
		case "opaque":
			ch.opaque = val
		case "qop":
			ch.qop = val
		case "algorithm":
			ch.algorithm = val
		case "stale":
			ch.stale = strings.EqualFold(val, "true")
		}
	}
	return ch
}
