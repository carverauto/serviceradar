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
	basicHeader        string
	useBasic           bool
	digest             *digestChallenge
	cnonceSeq          uint64
	// expectedRealm, when set, is the only one that gets an answer. otherRealm
	// reports that the camera asked for another.
	expectedRealm string
	otherRealm    bool
}

var digestCNonce = func(seq uint64) string {
	seed := fmt.Sprintf("%d:%d", time.Now().UnixNano(), seq)
	sum := sha256.Sum256([]byte(seed))
	return hex.EncodeToString(sum[:8])
}

func newAxisHTTPClient(cfg Config, fallbackTimeout time.Duration) (*axisHTTPClient, error) {
	httpCfg := cfg.CameraPluginConfig
	httpCfg.Host = axisHTTPBaseHost(cfg)

	base, err := sdk.NewCameraHTTPClient(httpCfg, fallbackTimeout)
	if err != nil {
		return nil, err
	}

	basicHeader := base.AuthHeader
	base.AuthHeader = ""

	return &axisHTTPClient{
		base:               base,
		basicHeader:        basicHeader,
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
	if c == nil || c.base == nil || c.base.Timeout <= 0 {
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
	return c.doContextBefore(ctx, req, nil)
}

// doContextBefore is DoContext with an optional cutoff: the challenge retry is
// sent only while a whole millisecond is left before it, with no longer a
// timeout than what is left.
func (c *axisHTTPClient) doContextBefore(
	ctx context.Context,
	req sdk.HTTPRequest,
	cutoff *axisFleetBudget,
) (*sdk.HTTPResponse, error) {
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

	if header := c.cachedAuthHeader(method, req.URL); header != "" {
		req = cloneRequestWithAuth(req, header)
	}

	resp, err := c.base.DoContext(ctx, req)
	if err != nil {
		return nil, err
	}
	if resp.Status != http.StatusUnauthorized || !c.HasCredentials() {
		return resp, nil
	}

	header := c.answerChallenge(method, req.URL, resp.Header("WWW-Authenticate"))
	if header == "" {
		return resp, nil
	}
	retry := cloneRequestWithAuth(req, header)
	if cutoff != nil {
		timeout, ok := cutoff.requestTimeout(time.Duration(retry.TimeoutMS)*time.Millisecond, 1)
		if !ok {
			return resp, nil
		}
		retry.TimeoutMS = int(timeout.Milliseconds())
	}
	return c.base.DoContext(ctx, retry)
}

func (c *axisHTTPClient) cachedAuthHeader(method, rawURL string) string {
	if !c.HasCredentials() {
		return ""
	}
	if c.digest != nil {
		if header, ok := c.buildDigestHeader(method, rawURL); ok {
			return header
		}
	}
	if c.useBasic {
		return c.basicHeader
	}
	return ""
}

func (c *axisHTTPClient) answerChallenge(method, rawURL, wwwAuthenticate string) string {
	challenge, ok := parseDigestChallenge(wwwAuthenticate)
	if c.expectedRealm != "" && (!ok || challenge.realm != c.expectedRealm) {
		c.otherRealm = true
		return ""
	}
	if ok {
		c.digest = challenge
		c.useBasic = false
		if header, built := c.buildDigestHeader(method, rawURL); built {
			return header
		}
		c.digest = nil
	}
	if c.useBasic {
		return ""
	}
	c.digest = nil
	c.useBasic = true
	return c.basicHeader
}

// BuildWebSocketAuthHeader produces an Authorization header for the AXIS VAPIX
// WebSocket handshake. It reuses the scheme negotiated over HTTP. Without
// cached authentication, it probes the same path over HTTP and falls back
// to Basic if the probe fails or yields no usable Digest challenge.
func (c *axisHTTPClient) BuildWebSocketAuthHeader(ctx context.Context, wsPath string) string {
	if c == nil || !c.HasCredentials() {
		return ""
	}
	wsURL := c.base.URL(wsPath)
	if header := c.cachedAuthHeader(http.MethodGet, wsURL); header != "" {
		return header
	}
	timeout, ok := axisStepTimeout(ctx, c.Timeout())
	if !ok {
		return c.basicHeader
	}
	resp, err := c.base.DoContext(ctx, sdk.HTTPRequest{
		Method:       http.MethodGet,
		URL:          wsURL,
		ResponseMode: sdk.ResponseModeEnvelope,
		TimeoutMS:    int(timeout.Milliseconds()),
	})
	if err == nil && resp != nil {
		if challenge, ok := parseDigestChallenge(resp.Header("WWW-Authenticate")); ok {
			c.digest = challenge
			if header, built := c.buildDigestHeader(http.MethodGet, wsURL); built {
				return header
			}
			c.digest = nil
		}
	}
	return c.basicHeader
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
	return digestCNonce(c.cnonceSeq)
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
	hashFn, normalizedAlg, ok := digestHasher(ch.algorithm)
	if !ok {
		return "", false
	}

	ha1 := digestHash(hashFn, c.username+":"+ch.realm+":"+c.password)
	cnonce := ""
	qop := selectDigestQOP(ch.qop)
	ncHex := ""

	if qop != "" {
		ch.nc++
		ncHex = fmt.Sprintf("%08x", ch.nc)
		cnonce = c.nextCNonce()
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
	b.WriteString(`", algorithm=`)
	b.WriteString(normalizedAlg)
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

func digestHasher(algorithm string) (func() hash.Hash, string, bool) {
	switch strings.ToUpper(strings.TrimSpace(algorithm)) {
	case "", "MD5":
		return md5.New, "MD5", true
	case "SHA-256":
		return sha256.New, "SHA-256", true
	default:
		return nil, "", false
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
		if strings.TrimSpace(ch.qop) != "" && selectDigestQOP(ch.qop) == "" {
			continue
		}
		_, normalized, ok := digestHasher(ch.algorithm)
		if !ok {
			continue
		}
		rank := 1
		if normalized == "SHA-256" {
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
