package dsm

import (
	"bytes"
	"context"
	"crypto/rand"
	"crypto/x509"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"net/url"
	"slices"
	"strconv"
	"strings"
	"time"

	"github.com/carverauto/serviceradar/go/pkg/addon"
	"github.com/tetratelabs/wazero"
	"github.com/tetratelabs/wazero/api"
)

const (
	pluginID           = "synology-packages"
	handler            = "synology_packages.v1"
	maxPageBytes       = 128 * 1024
	invalid      int32 = -1
	denied       int32 = -2
	tooLarge     int32 = -3
	unsupported  int32 = -4
	unavailable  int32 = -5
)

// Binding describes a single scheduled or on-demand read. A trusted caller
// supplies the approved assignment, trust roots and broker grant independently
// of any guest-controlled data. No production grant issuer is enabled yet.
type Binding struct {
	AgentID   string
	DeviceUID string
	Origin    string
	Grant     addon.CredentialBrokerGrant
	Roots     *x509.CertPool
	Broker    addon.CredentialResolver
}

// Page is one bounded collection. FinalPage describes transport completion.
// A visible-only view never authorizes retiring an unobserved service.
type Page struct {
	Schema       string        `json:"schema"`
	DeviceUID    string        `json:"device_uid"`
	Source       string        `json:"source"`
	CollectionID string        `json:"collection_id"`
	ObservedAt   time.Time     `json:"observed_at"`
	PageNumber   int           `json:"page_number"`
	FinalPage    bool          `json:"final_page"`
	Coverage     string        `json:"coverage"`
	Services     []Observation `json:"services"`
}

// Observation identifies a service within the device and source. State is
// lifecycle evidence only. The record has no endpoint, alert or check policy.
type Observation struct {
	ServiceID string `json:"service_id"`
	Version   string `json:"version,omitempty"`
	State     string `json:"state"`
}

func (b Binding) allowed() bool {
	g := b.Grant
	return b.Broker != nil && g.Schema == addon.CredentialBrokerGrantSchemaV2 &&
		g.GrantType == handler && g.ResolutionLocation == "agent" &&
		strings.TrimSpace(g.GrantID) != "" && strings.TrimSpace(g.CredentialRuleID) != "" &&
		strings.TrimSpace(g.CredentialSecretRef) != "" &&
		g.Consumer["kind"] == "plugin" && g.Consumer["id"] == pluginID && g.Consumer["purpose"] == "package_discovery" &&
		g.Target.Kind == "device" && strings.TrimSpace(b.AgentID) != "" && g.Target.AgentID == b.AgentID &&
		strings.TrimSpace(b.DeviceUID) != "" && g.Target.DeviceUID == b.DeviceUID && g.Target.BaseURL == b.Origin &&
		len(g.Inject) == 0 && b.exactAuthority()
}

func (b Binding) exactAuthority() bool {
	origin, err := url.Parse(b.Origin)
	if err != nil || origin.Scheme != "https" || origin.Hostname() == "" ||
		strings.ContainsAny(origin.Hostname(), "*%") || b.Origin != "https://"+origin.Host {
		return false
	}
	port := 443
	if origin.Port() != "" {
		port, err = strconv.Atoi(origin.Port())
		if err != nil || port <= 0 || port > 65535 {
			return false
		}
	}
	acl := b.Grant.Allow
	return slices.Equal(acl.Schemes, []string{"https"}) &&
		slices.Equal(acl.Hosts, []string{origin.Hostname()}) &&
		slices.Equal(acl.Ports, []int{port}) &&
		slices.Equal(acl.Methods, []string{http.MethodPost}) &&
		slices.Equal(acl.Paths, []string{path}) &&
		acl.RequestBody == (addon.CredentialBrokerRequestBodyPolicy{
			Mode: addon.CredentialBrokerRequestBodyModeTrustedRewrite, Handler: handler,
		})
}

// execution belongs to one synchronous Wasm invocation. Each import can
// succeed once only, and failed reads leave nothing the guest can emit.
type execution struct {
	binding  Binding
	expires  time.Time
	observed time.Time
	started  bool
	rows     []row
	admit    func(context.Context, Page) error
}

// Register adds only the two discovery operations to a dedicated guest host.
// The caller owns submit_result and must confirm durable admission before
// returning nil from admit. The list ABI accepts no operation or body.
func (b Binding) Register(builder wazero.HostModuleBuilder, admit func(context.Context, Page) error) error {
	expires, err := time.Parse(time.RFC3339Nano, b.Grant.ExpiresAt)
	if err != nil || !time.Now().Before(expires) || !b.allowed() || admit == nil {
		return errDenied
	}
	run := &execution{binding: b, expires: expires, admit: admit}
	builder.NewFunctionBuilder().WithFunc(run.list).Export("dsm_package_list")
	builder.NewFunctionBuilder().WithFunc(run.emit).Export("emit_inventory_batch")
	return nil
}

func (e *execution) read(ctx context.Context) ([]row, error) {
	b := e.binding
	if e.started || !b.allowed() || !time.Now().Before(e.expires) {
		return nil, errDenied
	}
	e.started = true
	ctx, cancel := context.WithDeadline(ctx, e.expires)
	defer cancel()
	client := newClient(b.Origin, b.Roots)
	if err := client.compatible(ctx); err != nil {
		return nil, err
	}
	material, err := b.Broker.ResolveCredentialGrant(ctx, b.Grant)
	if err != nil {
		return nil, errDenied
	}
	if material.LeaseExpiresAt.Before(e.expires) {
		e.expires = material.LeaseExpiresAt
	}
	e.observed = time.Now().UTC()
	return client.packages(ctx, material)
}

func (e *execution) list(ctx context.Context, mod api.Module, ptr, size uint32) int32 {
	if mod.Memory() == nil || size == 0 || size > maxPageBytes {
		return invalid
	}
	if _, ok := mod.Memory().Read(ptr, size); !ok {
		return invalid
	}
	rows, err := e.read(ctx)
	switch {
	case errors.Is(err, errDenied):
		return denied
	case errors.Is(err, errTooLarge):
		return tooLarge
	case errors.Is(err, errUnsupported):
		return unsupported
	case err != nil:
		return unavailable
	}
	data, err := json.Marshal(rows)
	if err != nil {
		return unavailable
	}
	if len(data) > int(size) {
		return tooLarge
	}
	if !mod.Memory().Write(ptr, data) {
		return invalid
	}
	e.rows = rows
	return int32(len(data))
}

func (e *execution) emit(ctx context.Context, mod api.Module, ptr, size uint32) int32 {
	rows := e.rows
	e.rows = nil
	if len(rows) == 0 || ctx.Err() != nil || !time.Now().Before(e.expires) {
		return denied
	}
	if mod.Memory() == nil || size == 0 || size > maxPageBytes {
		return invalid
	}
	data, ok := mod.Memory().Read(ptr, size)
	if !ok {
		return invalid
	}
	var services []Observation
	decoder := json.NewDecoder(bytes.NewReader(data))
	decoder.DisallowUnknownFields()
	if decoder.Decode(&services) != nil || decoder.Decode(new(any)) != io.EOF || len(services) != len(rows) {
		return invalid
	}
	for i, s := range services {
		if !rows[i].matches(s) {
			return invalid
		}
	}
	page := Page{
		Schema: "serviceradar.service_observation.v1", Source: pluginID, DeviceUID: e.binding.DeviceUID,
		ObservedAt: e.observed, CollectionID: rand.Text(), PageNumber: 1, FinalPage: true, Coverage: "visible_only",
		Services: services,
	}
	if e.admit(ctx, page) != nil {
		return unavailable
	}
	return 0
}

// Recheck the projected list before stamping it with the host's identity.
// The guest cannot add a package, change its version or upgrade an unknown.
func (r row) matches(s Observation) bool {
	if s.ServiceID != r.ID || s.Version != r.Version {
		return false
	}
	if r.Status == "stop" {
		return s.State == "stopped"
	}
	return s.State == r.Status
}
