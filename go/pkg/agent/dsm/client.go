// Package dsm implements the host-owned package read. The guest cannot supply
// request data, select an API version or access the DSM session.
package dsm

import (
	"context"
	"crypto/tls"
	"crypto/x509"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"net/url"
	"regexp"
	"strings"
	"time"

	"github.com/carverauto/serviceradar/go/pkg/addon"
)

const (
	path        = "/webapi/entry.cgi"
	authAPI     = "SYNO.API.Auth"
	packageAPI  = "SYNO.Core.Package"
	maxPackages = 256
	maxBody     = 2 << 20
)

var (
	errDenied      = errors.New("DSM access denied")
	errUnsupported = errors.New("DSM package API unsupported")
	errTooLarge    = errors.New("DSM response exceeds the collection limit")
	errUnavailable = errors.New("DSM collection unavailable")
	errLogout      = errors.New("DSM logout unconfirmed")
	packageID      = regexp.MustCompile(`^[a-zA-Z0-9][a-zA-Z0-9_.-]{0,127}$`)
	packageVersion = regexp.MustCompile(`^[a-zA-Z0-9][a-zA-Z0-9_.+-]{0,127}$`)
)

type client struct {
	endpoint string
	http     *http.Client
}

func newClient(origin string, roots *x509.CertPool) client {
	return client{
		endpoint: origin + path,
		http: &http.Client{
			Timeout: 5 * time.Second,
			Transport: &http.Transport{
				TLSClientConfig:   &tls.Config{MinVersion: tls.VersionTLS12, RootCAs: roots},
				DisableKeepAlives: true,
			},
			CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse },
		},
	}
}

type session struct {
	SID   string `json:"sid"`
	Token string `json:"synotoken"`
}

// post never returns provider text, request details or a transport error to the guest.
func (c client) post(ctx context.Context, session session, form url.Values, dest any) error {
	if session.SID != "" {
		form.Set("_sid", session.SID)
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, c.endpoint, strings.NewReader(form.Encode()))
	if err != nil {
		return errUnavailable
	}
	req.Header.Set("Content-Type", "application/x-www-form-urlencoded")
	if session.Token != "" {
		req.Header.Set("X-SYNO-TOKEN", session.Token)
	}
	resp, err := c.http.Do(req)
	if err != nil {
		return errUnavailable
	}
	defer func() { _ = resp.Body.Close() }()
	if resp.StatusCode != http.StatusOK {
		return errUnavailable
	}
	b, err := io.ReadAll(io.LimitReader(resp.Body, maxBody+1))
	if err != nil {
		return errUnavailable
	}
	defer clear(b)
	if len(b) > maxBody {
		return errTooLarge
	}
	var envelope struct {
		Success bool `json:"success"`
		Error   *struct {
			Code int `json:"code"`
		} `json:"error"`
		Data json.RawMessage `json:"data"`
	}
	if json.Unmarshal(b, &envelope) != nil {
		return errUnavailable
	}
	if envelope.Error != nil {
		switch envelope.Error.Code {
		case 102, 103, 104:
			return errUnsupported
		case 105, 106, 107, 119, 400, 401, 402, 403, 404, 406, 407:
			return errDenied
		default:
			return errUnavailable
		}
	}
	if !envelope.Success || (dest != nil && json.Unmarshal(envelope.Data, dest) != nil) {
		return errUnavailable
	}
	return nil
}

func (c client) compatible(ctx context.Context) error {
	var api map[string]struct {
		Path string `json:"path"`
		Min  int    `json:"minVersion"`
		Max  int    `json:"maxVersion"`
	}
	err := c.post(ctx, session{}, url.Values{
		"api": {"SYNO.API.Info"}, "version": {"1"}, "method": {"query"}, "query": {authAPI + "," + packageAPI},
	}, &api)
	if err != nil {
		return err
	}
	for name, version := range map[string]int{authAPI: 6, packageAPI: 2} {
		info := api[name]
		if info.Path != "entry.cgi" || info.Min < 1 || info.Min > version || info.Max < version {
			return errUnsupported
		}
	}
	return nil
}

type row struct {
	ID      string `json:"id"`
	Version string `json:"version,omitempty"`
	Status  string `json:"status"`
}

type inventory struct {
	Total    *int `json:"total"`
	Packages []struct {
		ID         string `json:"id"`
		Version    string `json:"version"`
		Additional struct {
			Status string `json:"status"`
		} `json:"additional"`
	} `json:"packages"`
}

func (i inventory) project() ([]row, error) {
	count := len(i.Packages)
	if count > maxPackages {
		return nil, errTooLarge
	}
	if count == 0 || i.Total != nil && *i.Total != count {
		return nil, errUnavailable
	}
	seen := make(map[string]bool, count)
	out := make([]row, 0, count)
	for _, pkg := range i.Packages {
		if !packageID.MatchString(pkg.ID) || seen[pkg.ID] {
			return nil, errUnavailable
		}
		seen[pkg.ID] = true
		item := row{ID: pkg.ID, Status: "unknown"}
		if packageVersion.MatchString(pkg.Version) {
			item.Version = pkg.Version
		}
		switch pkg.Additional.Status {
		case "running", "stop", "start_failed":
			item.Status = pkg.Additional.Status
		}
		out = append(out, item)
	}
	return out, nil
}

func (c client) packages(ctx context.Context, material addon.CredentialBrokerMaterial) ([]row, error) {
	user, password := material.Fields["username"], material.Fields["password"]
	if strings.TrimSpace(user) == "" || password == "" || !time.Now().Before(material.LeaseExpiresAt) {
		return nil, errDenied
	}
	ctx, cancel := context.WithDeadline(ctx, material.LeaseExpiresAt)
	defer cancel()
	var auth session
	err := c.post(ctx, session{}, url.Values{
		"api": {authAPI}, "method": {"login"}, "version": {"6"}, "account": {user}, "passwd": {password},
		"format": {"sid"}, "enable_syno_token": {"yes"},
	}, &auth)
	if err != nil {
		return nil, err
	}
	if strings.TrimSpace(auth.SID) == "" {
		return nil, errUnavailable
	}
	var list inventory
	readErr := c.post(ctx, auth, url.Values{
		"api": {packageAPI}, "version": {"2"}, "method": {"list"}, "additional": {`["status"]`},
	}, &list)
	// A cancelled observation still needs bounded, best-effort session closure.
	end, stop := context.WithTimeout(context.WithoutCancel(ctx), 2*time.Second)
	defer stop()
	if c.post(end, auth, url.Values{"api": {authAPI}, "version": {"6"}, "method": {"logout"}}, nil) != nil {
		return nil, errLogout
	}
	if readErr != nil {
		return nil, readErr
	}
	if ctx.Err() != nil {
		return nil, errDenied
	}
	return list.project()
}
