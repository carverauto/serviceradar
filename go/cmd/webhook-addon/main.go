// Command serviceradar-webhook-addon accepts GitHub deliveries from a local
// TLS reverse proxy and relays only allowlisted event fields to the agent.
package main

import (
	"context"
	"crypto/hmac"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"io"
	"log"
	"mime"
	"net"
	"net/http"
	"net/netip"
	"os"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/carverauto/serviceradar/go/pkg/addon"
	"github.com/carverauto/serviceradar/go/pkg/addon/sdk"
	"github.com/google/uuid"
)

const version = "0.1.2"

type config struct {
	Assignment string
	Revision   string
	Port       int
	Endpoints  []endpoint
}

type endpoint struct {
	ID            string
	Assignment    string
	Grant         string
	Previous      string
	RetireAt      int64
	Organizations []string
	Repositories  []string
	Subscriptions []string
	CIDRs         []netip.Prefix
	Limit         int
	MaxBytes      int64
}

type receiver struct {
	mu     sync.Mutex
	queue  *spool
	server *http.Server
	routes map[string]*route
	report []byte
}

var eventName = regexp.MustCompile(`^[a-z_]{1,64}$`)

type route struct {
	endpoint
	key, old addon.CredentialMaterial
	mu       sync.Mutex
	minute   int64
	used     int
}

func (*receiver) Info(context.Context) (addon.Info, error) {
	return addon.Info{ID: "webhook", Version: version, Capabilities: []string{addon.CapabilityRecordRelayV1}}, nil
}

func (a *receiver) Configure(ctx context.Context, data []byte) (addon.ConfigureResult, error) {
	a.mu.Lock()
	defer a.mu.Unlock()
	a.routes = nil
	invalid := addon.ConfigureResult{Error: "invalid webhook assignment or signing lease"}
	var cfg config
	bundle, err := addon.CredentialBundleFromConfig(data)
	if err != nil || json.Unmarshal(data, &cfg) != nil || uuid.Validate(cfg.Assignment) != nil || len(cfg.Revision) != 64 || cfg.Port < 1024 || cfg.Port > 65535 {
		return invalid, nil
	}
	routes := map[string]*route{}
	for _, ep := range cfg.Endpoints {
		key, ok := bundle.Find(ep.Grant)
		if !ok || !active(key) || ep.Limit < 1 || ep.MaxBytes < 1 || ep.MaxBytes > 4<<20 || uuid.Validate(ep.ID) != nil || ep.Assignment != cfg.Assignment {
			return invalid, nil
		}
		old, _ := bundle.Find(ep.Previous)
		routes["/api/webhooks/v1/"+ep.ID] = &route{endpoint: ep, key: key, old: old}
	}
	addr := "127.0.0.1:" + strconv.Itoa(cfg.Port)
	if a.server != nil && (addr != a.server.Addr || len(routes) == 0) {
		_ = a.server.Close()
		a.server = nil
	}
	if a.server == nil && len(routes) > 0 {
		listener, err := (&net.ListenConfig{}).Listen(ctx, "tcp", addr)
		if err != nil {
			return addon.ConfigureResult{Error: "webhook listener unavailable"}, nil
		}
		server := &http.Server{Addr: addr, Handler: a, ReadHeaderTimeout: 3 * time.Second, ReadTimeout: 5 * time.Second, WriteTimeout: 8 * time.Second, IdleTimeout: 30 * time.Second}
		a.server = server
		go func() {
			_ = server.Serve(listener)
			a.mu.Lock()
			defer a.mu.Unlock()
			if a.server == server {
				a.server = nil
			}
		}()
	}
	report, err := json.Marshal(map[string]any{"schema": "applied.v1", "revision": cfg.Revision, "assignment": cfg.Assignment, "received_at": time.Now().UTC()})
	if err != nil {
		return addon.ConfigureResult{Error: "webhook revision report unavailable"}, nil
	}
	// A full spool keeps the report until an acknowledgement frees capacity,
	// so the relay can still start and drain earlier deliveries.
	a.report = report
	a.flushReportLocked()
	a.routes = routes
	public, _ := json.Marshal(cfg)
	sum := sha256.Sum256(public)
	return addon.ConfigureResult{ConfigHash: hex.EncodeToString(sum[:]), Accepted: true}, nil
}

func (a *receiver) flushReport() {
	a.mu.Lock()
	defer a.mu.Unlock()
	a.flushReportLocked()
}

func (a *receiver) flushReportLocked() {
	if a.report != nil && a.queue.enqueue(a.report) == nil {
		a.report = nil
	}
}

func active(c addon.CredentialMaterial) bool {
	return c.Value != "" && c.LeaseExpiresAtUnix > time.Now().Unix()
}

func (a *receiver) Health(context.Context) (addon.Health, error) {
	a.mu.Lock()
	defer a.mu.Unlock()
	healthy := a.routes != nil && (a.server != nil || len(a.routes) == 0)
	for _, r := range a.routes {
		healthy = healthy && active(r.key)
	}
	if !healthy {
		return addon.Health{Status: addon.HealthDegraded, Version: version, DegradationReason: "listener or signing lease unavailable"}, nil
	}
	a.queue.mu.Lock()
	pending := len(a.queue.state.Pending)
	a.queue.mu.Unlock()
	if pending > 0 {
		// Degraded health stops the relay that drains this queue.
		return addon.Health{Status: addon.HealthHealthy, Version: version, DegradationReason: "queued records: " + strconv.Itoa(pending)}, nil
	}
	return addon.Health{Status: addon.HealthHealthy, Version: version}, nil
}

func (r *route) take() bool {
	r.mu.Lock()
	defer r.mu.Unlock()
	minute := time.Now().Unix() / 60
	if r.minute != minute {
		r.minute = minute
		r.used = 0
	}
	if r.used >= r.Limit {
		return false
	}
	r.used++
	return true
}

func signed(c addon.CredentialMaterial, body, signature []byte) bool {
	if !active(c) {
		return false
	}
	mac := hmac.New(sha256.New, []byte(c.Value))
	mac.Write(body)
	return hmac.Equal(mac.Sum(nil), signature)
}

func (r *route) allows(source string) bool {
	if len(r.CIDRs) == 0 {
		return true
	}
	ip, err := netip.ParseAddr(source)
	return err == nil && slices.ContainsFunc(r.CIDRs, func(p netip.Prefix) bool { return p.Contains(ip) })
}

func (a *receiver) ServeHTTP(w http.ResponseWriter, req *http.Request) {
	a.mu.Lock()
	r := a.routes[req.URL.Path]
	a.mu.Unlock()
	if r == nil || req.Method != http.MethodPost {
		w.WriteHeader(http.StatusNotFound)
		return
	}
	if !active(r.key) {
		w.WriteHeader(http.StatusServiceUnavailable)
		return
	}
	if req.Header.Get("X-Forwarded-Proto") != "https" || !r.allows(req.Header.Get("X-Real-IP")) {
		w.WriteHeader(http.StatusForbidden)
		return
	}
	if !r.take() {
		w.WriteHeader(http.StatusTooManyRequests)
		return
	}
	delivery, err := uuid.Parse(req.Header.Get("X-GitHub-Delivery"))
	media, _, mediaErr := mime.ParseMediaType(req.Header.Get("Content-Type"))
	if err != nil || mediaErr != nil || media != "application/json" {
		w.WriteHeader(http.StatusBadRequest)
		return
	}
	body, err := io.ReadAll(http.MaxBytesReader(w, req.Body, r.MaxBytes))
	if err != nil {
		w.WriteHeader(http.StatusRequestEntityTooLarge)
		return
	}
	sig, ok := strings.CutPrefix(req.Header.Get("X-Hub-Signature-256"), "sha256=")
	digest, err := hex.DecodeString(sig)
	if !ok || err != nil || !signed(r.key, body, digest) && (r.RetireAt <= time.Now().Unix() || !signed(r.old, body, digest)) {
		w.WriteHeader(http.StatusUnauthorized)
		return
	}
	kind := req.Header.Get("X-GitHub-Event")
	if !eventName.MatchString(kind) {
		w.WriteHeader(http.StatusBadRequest)
		return
	}
	payload, status := r.project(kind, body)
	if status != http.StatusOK {
		w.WriteHeader(status)
		return
	}
	data, err := json.Marshal(map[string]any{"schema": "github.v1", "endpoint": r.ID, "assignment": r.Assignment, "delivery": delivery.String(), "kind": kind, "payload": payload, "received_at": time.Now().UTC()})
	if err != nil || a.queue.enqueue(data) != nil {
		w.WriteHeader(http.StatusServiceUnavailable)
		return
	}
	w.WriteHeader(http.StatusAccepted)
}

// Decode selected scalars only. A nested object or extra input field cannot
// carry arbitrary webhook content into the durable spool.
type payload struct {
	HookID     int64  `json:"hook_id,omitempty"`
	Action     string `json:"action,omitempty"`
	Repository *struct {
		ID   int64  `json:"id"`
		Name string `json:"full_name"`
	} `json:"repository,omitempty"`
	Organization *struct {
		Login string `json:"login"`
	} `json:"organization,omitempty"`
	Deployment *struct {
		Environment string `json:"environment"`
		SHA         string `json:"sha"`
	} `json:"deployment,omitempty"`
	Status *struct {
		State   string `json:"state"`
		Created string `json:"created_at"`
	} `json:"deployment_status,omitempty"`
	Workflow *struct {
		ID         int64  `json:"workflow_id"`
		Branch     string `json:"head_branch"`
		SHA        string `json:"head_sha"`
		Conclusion string `json:"conclusion"`
		Updated    string `json:"updated_at"`
	} `json:"workflow_run,omitempty"`
	Release *struct {
		Tag     string `json:"tag_name"`
		Updated string `json:"updated_at"`
	} `json:"release,omitempty"`
	Pull *struct {
		Head struct {
			SHA string `json:"sha"`
		} `json:"head"`
		Updated string `json:"updated_at"`
	} `json:"pull_request,omitempty"`
	Ref   string `json:"ref,omitempty"`
	After string `json:"after,omitempty"`
}

func (r *route) project(kind string, body []byte) (payload, int) {
	var p payload
	if json.Unmarshal(body, &p) != nil {
		return p, http.StatusBadRequest
	}
	var org, repo string
	switch {
	case p.Repository != nil && p.Repository.ID > 0:
		repo = strings.ToLower(p.Repository.Name)
		parts := strings.Split(repo, "/")
		if len(parts) != 2 || parts[0] == "" || parts[1] == "" {
			return p, http.StatusBadRequest
		}
		org = parts[0]
	case kind == "ping" && p.Organization != nil && p.Organization.Login != "":
		org = strings.ToLower(p.Organization.Login)
	default:
		return p, http.StatusForbidden
	}
	if org == "" || len(r.Organizations) > 0 && !slices.Contains(r.Organizations, org) || len(r.Repositories) > 0 && !slices.Contains(r.Repositories, repo) {
		return p, http.StatusForbidden
	}
	if kind != "ping" && !slices.Contains(r.Subscriptions, kind) {
		return p, http.StatusNoContent
	}
	valid := map[string]bool{
		"ping":              p.HookID > 0,
		"deployment_status": p.Deployment != nil && p.Status != nil && p.Deployment.Environment != "" && p.Deployment.SHA != "" && p.Status.State != "",
		"workflow_run":      p.Workflow != nil && p.Workflow.ID > 0 && p.Workflow.Branch != "" && p.Workflow.SHA != "" && p.Action != "",
		"push":              p.Ref != "" && p.After != "",
		"pull_request":      p.Pull != nil && p.Pull.Head.SHA != "",
		"release":           p.Release != nil && p.Release.Tag != "",
	}
	if !valid[kind] {
		return p, http.StatusBadRequest
	}
	return p, http.StatusOK
}

func main() {
	q, err := openSpool(os.Getenv("SERVICERADAR_ADDON_STATE_DIR"))
	if err != nil {
		log.Fatal(err)
	}
	sdk.Serve(&receiver{queue: q})
}
