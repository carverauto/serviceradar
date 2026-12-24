// Package pki makes the certificates and the Erlang cookie of one bench run. They
// exist only in that run and are invented: no key or name comes from a deployment.
package pki

import (
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/hex"
	"encoding/pem"
	"errors"
	"fmt"
	"math/big"
	"net"
	"net/url"
	"time"
)

const (
	validity  = 48 * time.Hour
	partition = "uplink-bench"
	component = "agent"

	// RoleGateway, RoleCore and RoleAgent are the identities a bundle can have.
	RoleGateway = "gateway"
	RoleCore    = "core"
	RoleAgent   = "agent"
)

// ErrUnknownRole names a role no bundle exists for.
var ErrUnknownRole = errors.New("unknown role")

// Authority is the run's certificate authority.
type Authority struct {
	certificate *x509.Certificate
	key         *ecdsa.PrivateKey
	cookie      string
}

// Bundle maps file names to contents.
type Bundle map[string][]byte

// NewAuthority makes a fresh authority and cookie.
func NewAuthority() (*Authority, error) {
	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		return nil, err
	}
	template, err := newTemplate("uplink-bench-root")
	if err != nil {
		return nil, err
	}
	template.IsCA = true
	template.BasicConstraintsValid = true
	template.KeyUsage = x509.KeyUsageCertSign | x509.KeyUsageCRLSign
	der, err := x509.CreateCertificate(rand.Reader, template, template, key.Public(), key)
	if err != nil {
		return nil, err
	}
	certificate, err := x509.ParseCertificate(der)
	if err != nil {
		return nil, err
	}
	cookie := make([]byte, 32)
	if _, err := rand.Read(cookie); err != nil {
		return nil, err
	}
	return &Authority{certificate: certificate, key: key, cookie: hex.EncodeToString(cookie)}, nil
}

// Issue makes the files of one component. Hosts are the DNS names and addresses
// its clients use; name is the agent ID of an agent.
func (a *Authority) Issue(role, name string, hosts []string) (Bundle, error) {
	template, err := newTemplate(fmt.Sprintf("%s.%s.serviceradar", name, partition))
	if err != nil {
		return nil, err
	}
	template.KeyUsage = x509.KeyUsageDigitalSignature
	template.ExtKeyUsage = []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth, x509.ExtKeyUsageClientAuth}
	for _, host := range hosts {
		if address := net.ParseIP(host); address != nil {
			template.IPAddresses = append(template.IPAddresses, address)
		} else {
			template.DNSNames = append(template.DNSNames, host)
		}
	}

	switch role {
	case RoleAgent:
		template.URIs = []*url.URL{{Scheme: "spiffe", Host: "serviceradar.local", Path: "/" + component + "/" + partition + "/" + name}}
	case RoleGateway, RoleCore:
	default:
		return nil, fmt.Errorf("%w: %q", ErrUnknownRole, role)
	}

	certificate, key, err := a.sign(template)
	if err != nil {
		return nil, err
	}
	bundle := Bundle{
		"root.pem":        encode("CERTIFICATE", a.certificate.Raw),
		role + ".pem":     certificate,
		role + "-key.pem": key,
	}
	if role != RoleAgent {
		bundle["erlang_cookie"] = []byte(a.cookie)
	}
	return bundle, nil
}

func (a *Authority) sign(template *x509.Certificate) (certificate, key []byte, err error) {
	private, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		return nil, nil, err
	}
	der, err := x509.CreateCertificate(rand.Reader, template, a.certificate, private.Public(), a.key)
	if err != nil {
		return nil, nil, err
	}
	pkcs8, err := x509.MarshalPKCS8PrivateKey(private)
	if err != nil {
		return nil, nil, err
	}
	return encode("CERTIFICATE", der), encode("PRIVATE KEY", pkcs8), nil
}

func newTemplate(commonName string) (*x509.Certificate, error) {
	serial, err := rand.Int(rand.Reader, new(big.Int).Lsh(big.NewInt(1), 127))
	if err != nil {
		return nil, err
	}
	now := time.Now()
	return &x509.Certificate{
		SerialNumber: serial,
		Subject:      pkix.Name{CommonName: commonName},
		NotBefore:    now.Add(-time.Minute),
		NotAfter:     now.Add(validity),
	}, nil
}

func encode(kind string, der []byte) []byte {
	return pem.EncodeToMemory(&pem.Block{Type: kind, Bytes: der})
}
