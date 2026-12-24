package turnrelay

import (
	"crypto/tls"
	"fmt"
	"log/slog"
	"sync/atomic"
)

// certificate serves a TLS key pair and picks up a renewed one, so that a
// certificate renewal needs no restart.
type certificate struct {
	certFile, keyFile string
	log               *slog.Logger

	current atomic.Pointer[tls.Certificate]
	failing atomic.Bool
}

// reload keeps the last good pair when the files cannot be read or do not
// match, as in the middle of a renewal.
func (c *certificate) reload() error {
	pair, err := tls.LoadX509KeyPair(c.certFile, c.keyFile)
	if err != nil {
		if !c.failing.Swap(true) {
			c.log.Warn("TLS certificate cannot be loaded", "file", c.certFile, "error", err)
		}

		return fmt.Errorf("tls certificate: %w", err)
	}

	c.failing.Store(false)
	c.current.Store(&pair)

	return nil
}

func (c *certificate) config() *tls.Config {
	return &tls.Config{
		MinVersion: tls.VersionTLS12,
		GetCertificate: func(*tls.ClientHelloInfo) (*tls.Certificate, error) {
			return c.current.Load(), nil
		},
	}
}
