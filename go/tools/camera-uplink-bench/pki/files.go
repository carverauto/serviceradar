package pki

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"time"
)

const (
	headerTimeout = 5 * time.Second
	retryInterval = time.Second
)

var errRefused = errors.New("certificate server refused the request")

// Request asks the certificate server for one component's files.
type Request struct {
	Role  string
	Name  string
	Hosts []string
}

// Serve hands out bundles to anyone who can reach address, which in the bench is
// only its own namespace. It runs until ctx ends.
func Serve(ctx context.Context, address string, authority *Authority) error {
	mux := http.NewServeMux()
	mux.HandleFunc("GET /bundle", func(w http.ResponseWriter, r *http.Request) {
		query := r.URL.Query()
		bundle, err := authority.Issue(query.Get("role"), query.Get("name"), query["host"])
		if err != nil {
			http.Error(w, err.Error(), http.StatusBadRequest)
			return
		}
		_ = json.NewEncoder(w).Encode(bundle)
	})
	server := &http.Server{Addr: address, Handler: mux, ReadHeaderTimeout: headerTimeout}
	stop := context.AfterFunc(ctx, func() { _ = server.Close() })
	defer stop()
	if err := server.ListenAndServe(); !errors.Is(err, http.ErrServerClosed) {
		return err
	}
	return nil
}

// Fetch gets a bundle, waiting for the server to come up until ctx ends.
func Fetch(ctx context.Context, server string, request Request) (Bundle, error) {
	target := server + "/bundle?" + url.Values{
		"role": {request.Role}, "name": {request.Name}, "host": request.Hosts,
	}.Encode()
	for {
		bundle, err := fetchOnce(ctx, target)
		if err == nil || errors.Is(err, errRefused) {
			return bundle, err
		}
		select {
		case <-ctx.Done():
			return nil, errors.Join(ctx.Err(), err)
		case <-time.After(retryInterval):
		}
	}
}

func fetchOnce(ctx context.Context, target string) (Bundle, error) {
	request, err := http.NewRequestWithContext(ctx, http.MethodGet, target, http.NoBody)
	if err != nil {
		return nil, err
	}
	response, err := http.DefaultClient.Do(request)
	if err != nil {
		return nil, err
	}
	defer func() { _ = response.Body.Close() }()
	if response.StatusCode != http.StatusOK {
		return nil, fmt.Errorf("%w: %s", errRefused, response.Status)
	}
	var bundle Bundle
	if err := json.NewDecoder(response.Body).Decode(&bundle); err != nil {
		return nil, err
	}
	return bundle, nil
}

// Write stores the bundle in dir. For the two Erlang nodes it adds their TLS
// distribution options and the empty system configuration that keeps the release's
// own settings, which want a database, out of the bench.
func (b Bundle) Write(dir, role string) error {
	files := make(map[string][]byte, len(b)+2)
	for name, content := range b {
		files[name] = content
	}
	if role != RoleAgent {
		files["ssl_dist.conf"] = distributionOptions(dir, role)
		files["sys.config"] = []byte("[].\n")
	}
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return err
	}
	for name, content := range files {
		if err := os.WriteFile(filepath.Join(dir, name), content, 0o600); err != nil {
			return err
		}
	}
	return nil
}

// distributionOptions has the protocol, verification and mutual authentication of
// helm/serviceradar/files/distribution-tls.config.
func distributionOptions(dir, role string) []byte {
	common := fmt.Sprintf(
		`{certfile, "%[1]s/%[2]s.pem"}, {keyfile, "%[1]s/%[2]s-key.pem"}, {cacertfile, "%[1]s/root.pem"}, {versions, ['tlsv1.3']}, {verify, verify_peer}`,
		dir, role)
	return fmt.Appendf(nil,
		"[{server, [{fail_if_no_peer_cert, true}, %[1]s]},\n {client, [{server_name_indication, disable}, %[1]s]}].\n", common)
}
