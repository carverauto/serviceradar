package turnrelay

import (
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/stretchr/testify/require"
)

// Computed with openssl, so that this end and the minting end
// (ServiceRadar.WebRTC.IceCredentials.StaticSecret) share one known answer.
func TestRESTPasswordKnownAnswer(t *testing.T) {
	require.Equal(t, "A1NG7Ti198pKlXrvKgz6XM6K7WM=",
		restPassword(testSecret, "1893456000:0123456789abcdef0123456789abcdef"))
}

func TestParseUsername(t *testing.T) {
	for username, want := range map[string]int64{
		"1893456000:0123456789abcdef0123456789abcdef": 1893456000,
		"1893456000:actor:session:viewer":             1893456000, // remote desktop
		"0:x":                                         0,
	} {
		expiry, ok := parseUsername(username)
		require.True(t, ok, username)
		require.Equal(t, want, expiry)
	}

	for _, username := range []string{
		"", ":", "1893456000", "1893456000:", ":viewer", "-1:viewer", "+1893456000:viewer",
		" 1893456000:viewer", "0x70:viewer", "viewer:1893456000", "9223372036854775808:viewer",
	} {
		_, ok := parseUsername(username)
		require.False(t, ok, username)
	}
}

// The same bounds as the Elixir side, or one end would refuse what the other
// accepts.
func TestLoadSecret(t *testing.T) {
	shortest, longest := strings.Repeat("a", minSecretBytes), strings.Repeat("~", maxSecretBytes)

	for name, test := range map[string]struct {
		contents, want string
		err            error
	}{
		"shortest":         {contents: shortest, want: shortest},
		"longest, CRLF":    {contents: longest + "\r\n", want: longest},
		"too short":        {contents: shortest[1:], err: errSecretLength},
		"newline no byte":  {contents: shortest[1:] + "\n", err: errSecretLength},
		"too long":         {contents: longest + "a", err: errSecretLength},
		"space inside":     {contents: shortest + " " + shortest, err: errSecretBytes},
		"control byte":     {contents: shortest + "\x00", err: errSecretBytes},
		"not ASCII":        {contents: shortest + "\u00e9", err: errSecretBytes},
		"empty":            {err: errSecretLength},
		"far too long":     {contents: strings.Repeat("a", 1<<20), err: errSecretLength},
		"newline in front": {contents: "\n" + shortest, err: errSecretBytes},
	} {
		t.Run(name, func(t *testing.T) {
			path := filepath.Join(t.TempDir(), "shared-secret")
			require.NoError(t, os.WriteFile(path, []byte(test.contents), 0o600))

			secret, err := loadSecret(path)
			require.ErrorIs(t, err, test.err)
			require.Equal(t, test.want, secret)
		})
	}

	_, err := loadSecret(filepath.Join(t.TempDir(), "missing"))
	require.ErrorIs(t, err, os.ErrNotExist)
}
