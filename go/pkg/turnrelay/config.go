// Package turnrelay is ServiceRadar's TURN server: github.com/pion/turn with
// our own sockets, destination check, credential check, limits and counters.
//
// It relays only to the current media pods on the media port range. Media pods
// send straight to a viewer's relay address and hold no allocation here.
package turnrelay

import (
	"errors"
	"fmt"
	"net/netip"
	"strconv"
	"time"
)

// Environment variables read by ConfigFromEnv.
const (
	envRealm           = "TURN_RELAY_REALM"
	envSecretFile      = "TURN_RELAY_SHARED_SECRET_FILE"
	envMediaHost       = "TURN_RELAY_MEDIA_HOST"
	envMediaPortMin    = "TURN_RELAY_MEDIA_PORT_MIN"
	envMediaPortMax    = "TURN_RELAY_MEDIA_PORT_MAX"
	envMediaRefresh    = "TURN_RELAY_MEDIA_REFRESH_INTERVAL"
	envMediaStaleAfter = "TURN_RELAY_MEDIA_STALE_AFTER"
	envRelayAddress    = "TURN_RELAY_ADDRESS"
	envRelayPortMin    = "TURN_RELAY_PORT_MIN"
	envRelayPortMax    = "TURN_RELAY_PORT_MAX"
	envUDPListeners    = "TURN_RELAY_UDP_LISTENERS"
	envClientPort      = "TURN_RELAY_CLIENT_PORT"
	envTLSPort         = "TURN_RELAY_TLS_PORT"
	envTLSCertFile     = "TURN_RELAY_TLS_CERT_FILE"
	envTLSKeyFile      = "TURN_RELAY_TLS_KEY_FILE"
	envReceiveBuffer   = "TURN_RELAY_RECEIVE_BUFFER_BYTES"
	envSendBuffer      = "TURN_RELAY_SEND_BUFFER_BYTES"
	envMaxAllocations  = "TURN_RELAY_MAX_ALLOCATIONS_PER_CREDENTIAL"
	envMaxTCP          = "TURN_RELAY_MAX_TCP_CONNECTIONS"
	envStatusAddress   = "TURN_RELAY_STATUS_ADDRESS"
)

const (
	defaultClientPort     = 3478
	defaultTLSPort        = 5349
	defaultRelayPortMin   = 49160
	defaultRelayPortMax   = 49359
	defaultBufferBytes    = 8 << 20
	defaultMaxAllocations = 12
	defaultMaxTCP         = 1024
	defaultStatusAddress  = ":9478"
	defaultMediaRefresh   = 5 * time.Second
	defaultMediaStale     = 5 * time.Minute

	// lowestPort keeps every configured range out of the privileged ports.
	lowestPort     = 1024
	highestPort    = 65535
	maxListeners   = 64
	minBufferBytes = 64 << 10
	maxBufferBytes = 256 << 20
)

var (
	errMissing    = errors.New("is required")
	errOutOfRange = errors.New("is out of range")
	errPortRange  = errors.New("port range minimum is above its maximum")
	errTLSPair    = errors.New("needs both a certificate file and a key file")
	errStaleAfter = errors.New("must be longer than " + envMediaRefresh)
	errAddress    = errors.New("is not a unicast IP address")
)

// PortRange is an inclusive UDP port range.
type PortRange struct {
	Min, Max uint16
}

func (r PortRange) contains(port uint16) bool { return port >= r.Min && port <= r.Max }

func (r PortRange) size() int { return int(r.Max) - int(r.Min) + 1 }

// Config is the complete configuration of one relay.
type Config struct {
	Realm      string
	SecretFile string

	// MediaHost is a DNS name that resolves to one address per media pod.
	MediaHost    string
	MediaPorts   PortRange
	MediaRefresh time.Duration
	// MediaStaleAfter is how long the last known media pods are still offered
	// to new permissions when MediaHost no longer resolves. Running viewers
	// keep them for staleGrace more.
	MediaStaleAfter time.Duration

	// RelayAddress is this pod's address. Invalid means: find it.
	RelayAddress netip.Addr
	RelayPorts   PortRange

	// UDPListeners is the number of SO_REUSEPORT sockets; 0 follows the CPUs.
	UDPListeners int
	ClientPort   uint16
	TLSPort      uint16
	TLSCertFile  string
	TLSKeyFile   string

	ReceiveBuffer int
	SendBuffer    int

	MaxAllocationsPerCredential int
	MaxTCPConnections           int

	StatusAddress string
}

// envReader collects the first error so that ConfigFromEnv stays a flat list.
type envReader struct {
	get func(string) string
	err error
}

func (e *envReader) fail(name string, err error) {
	if e.err == nil {
		e.err = fmt.Errorf("%s: %w", name, err)
	}
}

func (e *envReader) required(name string) string {
	value := e.get(name)
	if value == "" {
		e.fail(name, errMissing)
	}

	return value
}

func (e *envReader) withDefault(name, fallback string) string {
	if value := e.get(name); value != "" {
		return value
	}

	return fallback
}

func (e *envReader) integer(name string, fallback, low, high int) int {
	value := e.get(name)
	if value == "" {
		return fallback
	}

	number, err := strconv.Atoi(value)
	if err != nil {
		e.fail(name, err)
		return fallback
	}

	if number < low || number > high {
		e.fail(name, errOutOfRange)
	}

	return number
}

func (e *envReader) port(name string, fallback int) uint16 {
	return uint16(e.integer(name, fallback, lowestPort, highestPort))
}

func (e *envReader) ports(minName, maxName string, fallback PortRange) PortRange {
	r := PortRange{Min: e.port(minName, int(fallback.Min)), Max: e.port(maxName, int(fallback.Max))}
	if r.Min > r.Max {
		e.fail(minName, errPortRange)
	}

	return r
}

func (e *envReader) duration(name string, fallback, low time.Duration) time.Duration {
	value := e.get(name)
	if value == "" {
		return fallback
	}

	d, err := time.ParseDuration(value)
	if err != nil {
		e.fail(name, err)
		return fallback
	}

	if d < low {
		e.fail(name, errOutOfRange)
	}

	return d
}

func (e *envReader) address(name string) netip.Addr {
	value := e.get(name)
	if value == "" {
		return netip.Addr{}
	}

	addr, err := netip.ParseAddr(value)
	if err != nil {
		e.fail(name, err)
		return netip.Addr{}
	}

	addr = addr.Unmap()
	if addr.IsUnspecified() || addr.IsMulticast() || addr.Zone() != "" {
		e.fail(name, errAddress)
	}

	return addr
}

// ConfigFromEnv reads and validates the configuration. get is os.Getenv.
func ConfigFromEnv(get func(string) string) (Config, error) {
	env := &envReader{get: get}

	// The media range must equal the range the media pods bind, so it has no
	// default that could silently differ from it.
	env.required(envMediaPortMin)
	env.required(envMediaPortMax)

	cfg := Config{
		Realm:           env.required(envRealm),
		SecretFile:      env.required(envSecretFile),
		MediaHost:       env.required(envMediaHost),
		MediaPorts:      env.ports(envMediaPortMin, envMediaPortMax, PortRange{Min: lowestPort, Max: lowestPort}),
		MediaRefresh:    env.duration(envMediaRefresh, defaultMediaRefresh, time.Second),
		MediaStaleAfter: env.duration(envMediaStaleAfter, defaultMediaStale, time.Second),
		RelayAddress:    env.address(envRelayAddress),
		RelayPorts: env.ports(envRelayPortMin, envRelayPortMax,
			PortRange{Min: defaultRelayPortMin, Max: defaultRelayPortMax}),
		UDPListeners:                env.integer(envUDPListeners, 0, 0, maxListeners),
		ClientPort:                  env.port(envClientPort, defaultClientPort),
		TLSPort:                     env.port(envTLSPort, defaultTLSPort),
		TLSCertFile:                 get(envTLSCertFile),
		TLSKeyFile:                  get(envTLSKeyFile),
		ReceiveBuffer:               env.integer(envReceiveBuffer, defaultBufferBytes, minBufferBytes, maxBufferBytes),
		SendBuffer:                  env.integer(envSendBuffer, defaultBufferBytes, minBufferBytes, maxBufferBytes),
		MaxAllocationsPerCredential: env.integer(envMaxAllocations, defaultMaxAllocations, 1, highestPort),
		MaxTCPConnections:           env.integer(envMaxTCP, defaultMaxTCP, 1, highestPort),
		StatusAddress:               env.withDefault(envStatusAddress, defaultStatusAddress),
	}

	if (cfg.TLSCertFile == "") != (cfg.TLSKeyFile == "") {
		env.fail(envTLSCertFile, errTLSPair)
	}

	if cfg.MediaStaleAfter <= cfg.MediaRefresh {
		env.fail(envMediaStaleAfter, errStaleAfter)
	}

	if env.err != nil {
		return Config{}, env.err
	}

	return cfg, nil
}
