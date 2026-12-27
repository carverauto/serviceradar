package main

import (
	"context"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strings"
)

const (
	appWebNG        = "serviceradar_web_ng"
	appCoreELX      = "serviceradar_core_elx"
	appAgentGateway = "serviceradar_agent_gateway"
	appNVR          = "serviceradar_nvr"

	distName = "name"
	distNone = "none"
	strTrue  = "true"

	defaultCertDir     = "/etc/serviceradar/certs"
	defaultWebCookie   = "/etc/serviceradar/cookie"
	defaultWebSSLConf  = "/etc/serviceradar/ssl_dist.conf"
	defaultDevCookie   = "serviceradar_dev_cookie"
	defaultWebNodePref = "serviceradar_web_ng"
	defaultCoreNode    = "serviceradar_core"
	defaultGWNode      = "serviceradar_agent_gateway"
)

var (
	errManagedPolicyIncomplete = errors.New("managed peer policy requires both SERVICERADAR_CERT_POLICY_URL and SERVICERADAR_CERT_POLICY_KEY_FILE")
	errManagedDistConfigCount  = errors.New("expected exactly one packaged managed distribution configuration")
	errInvalidSSLDistOptfile   = errors.New("erlang distribution TLS options file is missing, unreadable, or empty")
	errManagedDistFile         = errors.New("managed peer policy setting must name a regular file")
	errManagedDistPath         = errors.New("managed peer policy path must be absolute without whitespace, quotes, backslashes or control characters")
)

// managedDistFiles lists the settings that must each name a regular file
// before OTP starts in managed mode, the same check the evaluated option file
// made before OTP 29.2.1.
func managedDistFiles() []string {
	return []string{
		"SERVICERADAR_DIST_CERT_FILE",
		"SERVICERADAR_DIST_KEY_FILE",
		"SERVICERADAR_DIST_CA_FILE",
		"SERVICERADAR_CERT_POLICY_KEY_FILE",
	}
}

type envMap map[string]string

func newEnvMap(environ []string) envMap {
	m := make(envMap, len(environ)+16)
	for _, entry := range environ {
		k, v, ok := strings.Cut(entry, "=")
		if ok {
			m[k] = v
		}
	}
	return m
}

func (e envMap) get(key string) string {
	return e[key]
}

func (e envMap) nonEmptyOr(key, fallback string) string {
	if v := e[key]; v != "" {
		return v
	}
	return fallback
}

func (e envMap) appendErlFlag(flag string) {
	if existing := e["ERL_FLAGS"]; existing != "" {
		e["ERL_FLAGS"] = existing + " " + flag
	} else {
		e["ERL_FLAGS"] = flag
	}
}

func (e envMap) toSlice() []string {
	out := make([]string, 0, len(e))
	for k, v := range e {
		out = append(out, k+"="+v)
	}
	return out
}

func isRegularFile(path string) bool {
	info, err := os.Stat(path)
	return err == nil && info.Mode().IsRegular()
}

func pathExistsLstat(path string) bool {
	_, err := os.Lstat(path)
	return err == nil
}

func isReadableNonEmptyRegularFile(path string) bool {
	info, err := os.Stat(path)
	if err != nil || !info.Mode().IsRegular() || info.Size() <= 0 {
		return false
	}
	f, err := os.Open(path)
	if err != nil {
		return false
	}
	_ = f.Close()
	return true
}

// isERLFlagsWord reports whether path is absolute and survives ERL_FLAGS word
// splitting unchanged: erlexec splits on whitespace and treats quotes and
// backslashes specially, so those bytes and control characters are refused.
func isERLFlagsWord(path string) bool {
	if !strings.HasPrefix(path, "/") {
		return false
	}
	for i := 0; i < len(path); i++ {
		switch c := path[i]; {
		case c <= ' ', c == 0x7f, c == '"', c == '\'', c == '\\':
			return false
		}
	}
	return true
}

func readTrimmedFile(path string) (string, error) {
	raw, err := os.ReadFile(path)
	if err != nil {
		return "", err
	}
	return strings.TrimRight(string(raw), "\r\n"), nil
}

func canonicalHostname(
	hostnameFn func() (string, error),
	lookupCNAME func(context.Context, string) (string, error),
) (string, error) {
	host, err := hostnameFn()
	if err != nil {
		return "", err
	}
	if canonical, err := lookupCNAME(context.Background(), host); err == nil && canonical != "" {
		return strings.TrimSuffix(canonical, "."), nil
	}
	return host, nil
}

func resolveHostname(e envMap, fallback string, hostnameFn func() (string, error)) string {
	if h := e.get("HOSTNAME"); h != "" {
		return h
	}
	if hostnameFn != nil {
		if h, err := hostnameFn(); err == nil && h != "" {
			return h
		}
	}
	return fallback
}

func applyManagedPeerPolicy(e envMap, releaseRoot string) error {
	url := e.get("SERVICERADAR_CERT_POLICY_URL")
	policyKeyFile := e.get("SERVICERADAR_CERT_POLICY_KEY_FILE")
	if url == "" && policyKeyFile == "" {
		return nil
	}
	if url == "" || policyKeyFile == "" {
		return errManagedPolicyIncomplete
	}

	pattern := filepath.Join(releaseRoot, "lib", "serviceradar_core-*", "priv", "managed_ssl_dist.config")
	matches, err := filepath.Glob(pattern)
	if err != nil {
		return fmt.Errorf("glob managed distribution config: %w", err)
	}

	valid := make([]string, 0, len(matches))
	for _, m := range matches {
		if isRegularFile(m) {
			valid = append(valid, m)
		}
	}
	if len(valid) != 1 {
		return fmt.Errorf("%w (found %d under %s)", errManagedDistConfigCount, len(valid), releaseRoot)
	}

	// OTP reads the packaged file as data, so the certificate paths reach OTP
	// as -ssl_dist_opt values. The file's own options take precedence over
	// them, which keeps its verification policy fixed.
	for _, name := range managedDistFiles() {
		if !isRegularFile(e.get(name)) {
			return fmt.Errorf("%w: %s", errManagedDistFile, name)
		}
	}
	certFile := e.get("SERVICERADAR_DIST_CERT_FILE")
	keyFile := e.get("SERVICERADAR_DIST_KEY_FILE")
	caFile := e.get("SERVICERADAR_DIST_CA_FILE")
	for _, p := range []struct{ name, path string }{
		{"RELEASE_ROOT", valid[0]},
		{"SERVICERADAR_DIST_CERT_FILE", certFile},
		{"SERVICERADAR_DIST_KEY_FILE", keyFile},
		{"SERVICERADAR_DIST_CA_FILE", caFile},
	} {
		if !isERLFlagsWord(p.path) {
			return fmt.Errorf("%w: %s", errManagedDistPath, p.name)
		}
	}

	e.appendErlFlag("-ssl_dist_opt" +
		" server_certfile " + certFile + " server_keyfile " + keyFile + " server_cacertfile " + caFile +
		" client_certfile " + certFile + " client_keyfile " + keyFile + " client_cacertfile " + caFile)
	e["SSL_DIST_OPTFILE"] = valid[0]
	e["ENABLE_TLS_DIST"] = strTrue
	e["CLUSTER_TLS_ENABLED"] = strTrue
	return nil
}

func applyAppReleaseEnv(
	e envMap,
	service, releaseRoot string,
	hostnameFn func() (string, error),
	stdout io.Writer,
) error {
	switch service {
	case appWebNG:
		return applyWebNGEnv(e, releaseRoot, stdout)
	case appCoreELX:
		return applyClusterNodeEnv(e, releaseRoot, defaultCoreNode, false, hostnameFn)
	case appAgentGateway:
		return applyClusterNodeEnv(e, releaseRoot, defaultGWNode, true, hostnameFn)
	case appNVR:
		e["RELEASE_DISTRIBUTION"] = distNone
		return nil
	default:
		return nil
	}
}

func applyWebNGEnv(e envMap, releaseRoot string, stdout io.Writer) error {
	e["RELEASE_DISTRIBUTION"] = e.nonEmptyOr("RELEASE_DISTRIBUTION", distName)
	host := e.nonEmptyOr("HOSTNAME", "localhost")
	e["RELEASE_NODE"] = e.nonEmptyOr("RELEASE_NODE", defaultWebNodePref+"@"+host)

	if err := applyManagedPeerPolicy(e, releaseRoot); err != nil {
		return err
	}

	if e.nonEmptyOr("CLUSTER_TLS_ENABLED", "false") == strTrue {
		optFile := e.nonEmptyOr("SSL_DIST_OPTFILE", defaultWebSSLConf)
		e["SSL_DIST_OPTFILE"] = optFile
		if !isReadableNonEmptyRegularFile(optFile) {
			return fmt.Errorf("%w: %s", errInvalidSSLDistOptfile, optFile)
		}
		e.appendErlFlag("-proto_dist inet_tls -ssl_dist_optfile " + optFile)
		if _, err := fmt.Fprintf(stdout, "TLS distribution enabled with config: %s\n", optFile); err != nil {
			return fmt.Errorf("report TLS distribution config: %w", err)
		}
	}

	if e.get("RELEASE_COOKIE") == "" {
		if cookieFile := e.get("RELEASE_COOKIE_FILE"); cookieFile != "" && isRegularFile(cookieFile) {
			cookie, err := readTrimmedFile(cookieFile)
			if err != nil {
				return fmt.Errorf("read RELEASE_COOKIE_FILE %s: %w", cookieFile, err)
			}
			e["RELEASE_COOKIE"] = cookie
		} else if isRegularFile(defaultWebCookie) {
			cookie, err := readTrimmedFile(defaultWebCookie)
			if err != nil {
				return fmt.Errorf("read %s: %w", defaultWebCookie, err)
			}
			e["RELEASE_COOKIE"] = cookie
		}
	}

	e.appendErlFlag("+zdbbl 32768")
	return nil
}

func applyClusterNodeEnv(
	e envMap,
	releaseRoot, nodePrefix string,
	checkGatewayCertDir bool,
	hostnameFn func() (string, error),
) error {
	if e.get("RELEASE_NODE") == "" {
		host := resolveHostname(e, "localhost", hostnameFn)
		e["RELEASE_NODE"] = nodePrefix + "@" + host
	}
	e["RELEASE_DISTRIBUTION"] = e.nonEmptyOr("RELEASE_DISTRIBUTION", distName)

	if err := applyManagedPeerPolicy(e, releaseRoot); err != nil {
		return err
	}

	certDir := e.nonEmptyOr("SPIFFE_CERT_DIR", defaultCertDir)
	if checkGatewayCertDir {
		if gwDir := e.get("GATEWAY_CERT_DIR"); gwDir != "" {
			certDir = gwDir
		}
	}

	configuredOptFile := e.get("SSL_DIST_OPTFILE")
	optFile := configuredOptFile
	if optFile == "" {
		optFile = filepath.Join(certDir, "ssl_dist.conf")
	}
	explicitEnableTLS := e.get("ENABLE_TLS_DIST")
	enableTLS := e.nonEmptyOr("ENABLE_TLS_DIST", strTrue)

	if enableTLS == strTrue {
		if isReadableNonEmptyRegularFile(optFile) {
			e.appendErlFlag("-proto_dist inet_tls -ssl_dist_optfile " + optFile)
		} else if explicitEnableTLS == strTrue || configuredOptFile != "" || pathExistsLstat(optFile) {
			return fmt.Errorf("%w: %s", errInvalidSSLDistOptfile, optFile)
		}
	}

	if e.get("HIDDEN_NODE") != "" {
		e.appendErlFlag("-hidden")
	}

	if e.get("RELEASE_COOKIE") == "" {
		cookieFile := e.nonEmptyOr("RELEASE_COOKIE_FILE", filepath.Join(certDir, "erlang_cookie"))
		if isRegularFile(cookieFile) {
			cookie, err := readTrimmedFile(cookieFile)
			if err != nil {
				return fmt.Errorf("read cookie file %s: %w", cookieFile, err)
			}
			e["RELEASE_COOKIE"] = cookie
		} else {
			e["RELEASE_COOKIE"] = e.nonEmptyOr("ERLANG_COOKIE", defaultDevCookie)
		}
	}

	if e.nonEmptyOr("DEBUG_DIST", "false") == strTrue {
		e.appendErlFlag("-kernel inet_dist_listen_min 9100 -kernel inet_dist_listen_max 9155")
	}
	return nil
}
