package main

import (
	"crypto/md5"
	"crypto/rand"
	"encoding/hex"
	"fmt"
	"net"
	"strconv"
	"strings"
)

type strErr string

func (e strErr) Error() string { return string(e) }

const (
	errBudgetExhausted  = strErr("check timeout budget exhausted")
	errSIPMalformed     = strErr("malformed SIP response")
	errDigestChallenge  = strErr("invalid SIP Digest challenge")
	errDigestAlgo       = strErr("unsupported SIP Digest algorithm")
	maxSIPResponseBytes = 64 * 1024
)

type sipResponse struct {
	StatusCode, ContentLength int
	Reason                    string
	Headers                   map[string]string
	WWWAuth, ProxyAuth        []string
}
type digestChallenge struct{ Realm, Nonce, Opaque, QOP string }

func randomHex(n int) string { b := make([]byte, n); _, _ = rand.Read(b); return hex.EncodeToString(b) }
func md5Hex(s string) string { sum := md5.Sum([]byte(s)); return hex.EncodeToString(sum[:]) }

func sanitizeSIPUser(u string) string {
	if strings.IndexFunc(strings.TrimSpace(u), func(r rune) bool {
		return (r < 'a' || r > 'z') && (r < 'A' || r > 'Z') && (r < '0' || r > '9') && !strings.ContainsRune("._-+", r)
	}) >= 0 {
		return "serviceradar"
	}
	return firstNonEmpty(u, "serviceradar")
}

func buildSIPOptionsRequest(transport, host string, port, cseq int, fromUser, branch, callID, tag, authHeader string) string {
	uri := "sip:" + net.JoinHostPort(strings.TrimSpace(host), strconv.Itoa(port))
	return fmt.Sprintf("OPTIONS %s SIP/2.0\r\nVia: SIP/2.0/%s serviceradar.invalid:5060;branch=%s;rport\r\nMax-Forwards: 70\r\nFrom: <sip:%s@serviceradar.invalid>;tag=%s\r\nTo: <%s>\r\nCall-ID: %s@serviceradar.invalid\r\nCSeq: %d OPTIONS\r\nUser-Agent: ServiceRadar-Asterisk/0.1\r\n%sAccept: application/sdp\r\nContent-Length: 0\r\n\r\n", uri, transport, branch, sanitizeSIPUser(fromUser), tag, uri, callID, cseq, authHeader)
}

func parseSIPResponse(raw []byte) (sipResponse, error) {
	head, _, ok := strings.Cut(strings.ReplaceAll(string(raw), "\r\n", "\n"), "\n\n")
	lines := strings.Split(head, "\n")
	parts := strings.SplitN(strings.TrimSpace(lines[0]), " ", 3)
	code, err := 0, error(errSIPMalformed)
	if ok && len(parts) >= 2 && parts[0] == "SIP/2.0" && len(parts[1]) == 3 && parts[1][0] >= '1' && parts[1][0] <= '6' {
		code, err = strconv.Atoi(parts[1])
	}
	if err != nil {
		return sipResponse{}, errSIPMalformed
	}
	resp := sipResponse{StatusCode: code, Headers: make(map[string]string, len(lines))}
	if len(parts) == 3 {
		resp.Reason = strings.TrimSpace(parts[2])
	}
	for i := 1; i < len(lines); i++ {
		line := lines[i]
		for ; i+1 < len(lines) && len(lines[i+1]) > 0 && (lines[i+1][0] == ' ' || lines[i+1][0] == '\t'); i++ {
			line += " " + strings.TrimSpace(lines[i+1])
		}
		if k, v, has := strings.Cut(line, ":"); has {
			if k, v = strings.ToLower(strings.TrimSpace(k)), strings.TrimSpace(v); k == "www-authenticate" {
				resp.WWWAuth = append(resp.WWWAuth, v)
			} else if k == "proxy-authenticate" {
				resp.ProxyAuth = append(resp.ProxyAuth, v)
			}
			if resp.Headers[k] == "" {
				resp.Headers[k] = v
			}
		}
	}
	if cl := firstNonEmpty(resp.Headers["content-length"], resp.Headers["l"]); cl != "" {
		if resp.ContentLength, err = strconv.Atoi(cl); err != nil {
			return sipResponse{}, errSIPMalformed
		}
	}
	return resp, nil
}

func parseDigestChallenge(header string) (digestChallenge, error) {
	s := strings.TrimSpace(header)
	if len(s) < 7 || !strings.EqualFold(s[:7], "Digest ") {
		return digestChallenge{}, errDigestChallenge
	}
	rest, p := strings.TrimSpace(s[7:]), make(map[string]string, 6)
	for k, v, ok := strings.Cut(rest, "="); ok; k, v, ok = strings.Cut(rest, "=") {
		key, val := strings.ToLower(strings.TrimSpace(k)), ""
		if rest = strings.TrimSpace(v); strings.HasPrefix(rest, `"`) {
			var b strings.Builder
			i := 1
			for ; i < len(rest) && rest[i] != '"'; i++ {
				if rest[i] == '\\' {
					if i++; i >= len(rest) {
						return digestChallenge{}, errDigestChallenge
					}
				}
				b.WriteByte(rest[i])
			}
			if i >= len(rest) {
				return digestChallenge{}, errDigestChallenge
			}
			val, rest = b.String(), strings.TrimPrefix(strings.TrimSpace(rest[i+1:]), ",")
		} else {
			val, rest, _ = strings.Cut(rest, ",")
			val = strings.TrimSpace(val)
		}
		p[key] = val
	}
	if p["realm"] == "" || p["nonce"] == "" {
		return digestChallenge{}, errDigestChallenge
	} else if alg := p["algorithm"]; alg != "" && !strings.EqualFold(alg, "MD5") {
		return digestChallenge{}, errDigestAlgo
	} else if qop, hasQOP := p["qop"]; hasQOP {
		if !strings.Contains(","+strings.ToLower(strings.ReplaceAll(strings.ReplaceAll(qop, " ", ""), "\t", ""))+",", ",auth,") {
			return digestChallenge{}, errDigestChallenge
		}
		p["qop"] = "auth"
	}
	return digestChallenge{p["realm"], p["nonce"], p["opaque"], p["qop"]}, nil
}

func buildDigestAuthorization(ch digestChallenge, user, pass, method, uri, cnonce string) (string, string) {
	ha1, ha2 := md5Hex(user+":"+ch.Realm+":"+pass), md5Hex(method+":"+uri)
	resp, suffix := md5Hex(ha1+":"+ch.Nonce+":"+ha2), ""
	if ch.Opaque != "" {
		suffix += fmt.Sprintf(`, opaque=%q`, ch.Opaque)
	}
	if ch.QOP == "auth" {
		resp, suffix = md5Hex(ha1+":"+ch.Nonce+":00000001:"+cnonce+":auth:"+ha2), suffix+fmt.Sprintf(`, qop=auth, nc=00000001, cnonce=%q`, cnonce)
	}
	return fmt.Sprintf(`Digest username=%q, realm=%q, nonce=%q, uri=%q, response=%q, algorithm=MD5%s`, user, ch.Realm, ch.Nonce, uri, resp, suffix), resp
}
