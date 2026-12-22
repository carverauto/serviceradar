package onvifreplayer

import (
	"crypto/sha1" //nolint:gosec // ONVIF WS-UsernameToken PasswordDigest specifies SHA-1.
	"crypto/subtle"
	"encoding/base64"
	"encoding/xml"
	"io"
	"net/http"
	"strings"
)

const wsseDigestSuffix = "Digest"

type wsseToken struct {
	Username string
	Secret   string
	AuthMode string
	NonceB64 string
	Created  string
}

// ComputePasswordDigest computes the ONVIF WS-UsernameToken PasswordDigest:
// Base64(SHA-1(NonceBytes || Created || Password)).
func ComputePasswordDigest(nonceBytes []byte, created, password string) string {
	h := sha1.New() //nolint:gosec // Required by OASIS WS-Security UsernameToken 1.0 / ONVIF Core Spec.
	_, _ = h.Write(nonceBytes)
	_, _ = h.Write([]byte(created))
	_, _ = h.Write([]byte(password))
	return base64.StdEncoding.EncodeToString(h.Sum(nil))
}

func authorizeRequest(r *http.Request, body []byte, expectedUser, expectedPass string) bool {
	if expectedUser == "" && expectedPass == "" {
		return true
	}

	if user, pass, ok := r.BasicAuth(); ok {
		if constantTimeEqual(user, expectedUser) && constantTimeEqual(pass, expectedPass) {
			return true
		}
	}

	tok, ok := extractWSSEToken(body)
	if !ok {
		return false
	}
	if !constantTimeEqual(tok.Username, expectedUser) {
		return false
	}

	if strings.HasSuffix(tok.AuthMode, wsseDigestSuffix) || tok.NonceB64 != "" {
		nonceBytes, err := base64.StdEncoding.DecodeString(strings.TrimSpace(tok.NonceB64))
		if err != nil {
			return false
		}
		want := ComputePasswordDigest(nonceBytes, strings.TrimSpace(tok.Created), expectedPass)
		return constantTimeEqual(strings.TrimSpace(tok.Secret), want)
	}

	return constantTimeEqual(tok.Secret, expectedPass)
}

func extractWSSEToken(body []byte) (wsseToken, bool) {
	dec := xml.NewDecoder(strings.NewReader(string(body)))
	var tok wsseToken
	inToken := false
	found := false

	for {
		rawTok, err := dec.Token()
		if err == io.EOF {
			break
		}
		if err != nil {
			return wsseToken{}, false
		}

		switch elem := rawTok.(type) {
		case xml.StartElement:
			local := elem.Name.Local
			if local == "UsernameToken" {
				inToken = true
				found = true
				continue
			}
			if !inToken {
				continue
			}
			switch local {
			case "Username":
				var val string
				if err := dec.DecodeElement(&val, &elem); err == nil {
					tok.Username = strings.TrimSpace(val)
				}
			case "Password":
				for _, attr := range elem.Attr {
					if attr.Name.Local == "Type" {
						tok.AuthMode = attr.Value
					}
				}
				var val string
				if err := dec.DecodeElement(&val, &elem); err == nil {
					tok.Secret = strings.TrimSpace(val)
				}
			case "Nonce":
				var val string
				if err := dec.DecodeElement(&val, &elem); err == nil {
					tok.NonceB64 = strings.TrimSpace(val)
				}
			case "Created":
				var val string
				if err := dec.DecodeElement(&val, &elem); err == nil {
					tok.Created = strings.TrimSpace(val)
				}
			}
		case xml.EndElement:
			if elem.Name.Local == "UsernameToken" {
				inToken = false
			}
		}
	}

	return tok, found
}

func constantTimeEqual(a, b string) bool {
	if len(a) != len(b) {
		return false
	}
	return subtle.ConstantTimeCompare([]byte(a), []byte(b)) == 1
}
