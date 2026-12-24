package turnrelay

import (
	"crypto/hmac"
	"crypto/sha1"
	"encoding/base64"
	"errors"
	"fmt"
	"io"
	"net"
	"os"
	"strconv"
	"strings"
	"sync/atomic"
	"time"

	"github.com/pion/stun/v4"
	"github.com/pion/turn/v5"
)

// The bounds ServiceRadar.WebRTC.IceCredentials.StaticSecret enforces on the
// minting side. The file may carry one trailing CRLF.
const (
	minSecretBytes     = 32
	maxSecretBytes     = 512
	maxSecretFileBytes = maxSecretBytes + 2
)

// maxContinuation is how long a running allocation may outlast the expiry of
// its credential.
const maxContinuation = 12 * time.Hour

var (
	errSecretLength = errors.New("shared secret must be 32 to 512 bytes")
	errSecretBytes  = errors.New("shared secret must be printable ASCII without spaces")
)

// loadSecret reads the TURN REST shared secret without reading an oversized
// file to its end.
func loadSecret(path string) (string, error) {
	file, err := os.Open(path)
	if err != nil {
		return "", fmt.Errorf("shared secret: %w", err)
	}
	defer func() { _ = file.Close() }()

	contents, err := io.ReadAll(io.LimitReader(file, maxSecretFileBytes+1))
	if err != nil {
		return "", fmt.Errorf("shared secret: %w", err)
	}

	return parseSecret(contents)
}

func parseSecret(contents []byte) (string, error) {
	secret := strings.TrimRight(strings.TrimRight(string(contents), "\n"), "\r")
	if len(contents) > maxSecretFileBytes || len(secret) < minSecretBytes || len(secret) > maxSecretBytes {
		return "", errSecretLength
	}

	for i := range len(secret) {
		if secret[i] < '!' || secret[i] > '~' {
			return "", errSecretBytes
		}
	}

	return secret, nil
}

// parseUsername splits a TURN REST username, "<unix_expiry>:<subject>". The
// subject is opaque and may contain colons. The expiry stays a plain number,
// because time.Time overflows for the largest ones.
func parseUsername(username string) (expiry int64, ok bool) {
	seconds, subject, found := strings.Cut(username, ":")
	if !found || subject == "" {
		return 0, false
	}

	// ParseUint and not ParseInt: a sign is not part of the format.
	unix, err := strconv.ParseUint(seconds, 10, 63)
	if err != nil {
		return 0, false
	}

	return int64(unix), true
}

// restPassword is base64(HMAC-SHA1(secret, username)), the TURN REST password.
func restPassword(secret, username string) string {
	mac := hmac.New(sha1.New, []byte(secret))
	mac.Write([]byte(username))

	return base64.StdEncoding.EncodeToString(mac.Sum(nil))
}

// credentials checks TURN REST credentials.
type credentials struct {
	secret, realm string
	now           func() time.Time
	rejected      atomic.Uint64
}

// authenticate returns the key the request must be signed with. The library
// verifies the signature.
//
// The user ID is the complete username, so quotas count per minted credential.
func (c *credentials) authenticate(request *turn.RequestAttributes) (userID string, key []byte, ok bool) {
	var grace time.Duration
	if continuesAllocation(request.Method) {
		grace = maxContinuation
	}

	if !c.valid(request.Username, grace) {
		c.rejected.Add(1)
		return "", nil, false
	}

	password := restPassword(c.secret, request.Username)

	return request.Username, turn.GenerateAuthKey(request.Username, c.realm, password), true
}

// countResult counts requests with a wrong signature. It is the library's
// OnAuth, which it calls only for signed requests that authenticate accepted.
func (c *credentials) countResult(_, _ net.Addr, _, _, _, _ string, verified bool) {
	if !verified {
		c.rejected.Add(1)
	}
}

// valid reports whether a credential expired less than grace ago, or not yet.
func (c *credentials) valid(username string, grace time.Duration) bool {
	expiry, ok := parseUsername(username)

	// Neither side is negative, so the difference cannot overflow; expiry plus
	// grace could.
	return ok && c.now().Unix()-expiry < int64(grace/time.Second)
}

// mayContinue reports whether a running allocation of this credential may go on.
func (c *credentials) mayContinue(username string) bool {
	return c.valid(username, maxContinuation)
}

// continuesAllocation reports whether a method only works on an allocation the
// same credential already holds. A credential lives for minutes and a viewer
// plays for hours, so expiry stops new allocations at once and running ones
// after maxContinuation.
func continuesAllocation(method stun.Method) bool {
	return method == stun.MethodRefresh ||
		method == stun.MethodCreatePermission ||
		method == stun.MethodChannelBind
}
