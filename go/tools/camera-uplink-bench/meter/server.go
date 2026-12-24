package meter

import (
	"context"
	"encoding/json"
	"errors"
	"net/http"
	"runtime"
	"strconv"
	"time"
)

const headerTimeout = 5 * time.Second

// Snapshot is what a component reports about itself. Fields that a component does
// not have stay empty.
type Snapshot struct {
	Component   string `json:"component"`
	TimeUs      int64  `json:"time_us"`
	CPUUs       int64  `json:"cpu_us"`
	MemoryBytes uint64 `json:"memory_bytes"`
	Schedulers  int    `json:"schedulers"`
	CPUModel    string `json:"cpu_model"`
	// DelayBoundsMs lets the reader check that both languages use the same buckets.
	DelayBoundsMs []int64  `json:"delay_bounds_ms"`
	Cameras       []Camera `json:"cameras"`
	// RoundTrip is the gateway's distribution round trips, in delay buckets.
	RoundTrip []uint64 `json:"round_trip"`
	// Pipelines and PipelineQueueMax describe core's Membrane pipelines.
	Pipelines        int `json:"pipelines"`
	PipelineQueueMax int `json:"pipeline_queue_max"`
}

// Server answers /stats and /clock, and lets the measuring job start the load.
type Server struct {
	component string
	meter     *Meter
	started   chan struct{}
	http      http.Server
}

// NewServer serves m under the component's name. Start must be posted to /start
// before Started closes.
func NewServer(component, address string, m *Meter) *Server {
	s := &Server{component: component, meter: m, started: make(chan struct{})}
	mux := http.NewServeMux()
	mux.HandleFunc("GET /stats", s.stats)
	mux.HandleFunc("GET /clock", clock)
	mux.HandleFunc("POST /start", s.start())
	s.http = http.Server{Addr: address, Handler: mux, ReadHeaderTimeout: headerTimeout}
	return s
}

// Started closes when the measuring job asks for the load.
func (s *Server) Started() <-chan struct{} { return s.started }

// Run serves until ctx ends.
func (s *Server) Run(ctx context.Context) error {
	stop := context.AfterFunc(ctx, func() { _ = s.http.Close() })
	defer stop()
	if err := s.http.ListenAndServe(); !errors.Is(err, http.ErrServerClosed) {
		return err
	}
	return nil
}

func (s *Server) stats(w http.ResponseWriter, _ *http.Request) {
	cpu, memory, err := usage()
	if err != nil {
		http.Error(w, err.Error(), http.StatusInternalServerError)
		return
	}
	model, err := readText("/proc/cpuinfo", `(?m)^model name\s*:\s*(.+)$`)
	if err != nil {
		http.Error(w, err.Error(), http.StatusInternalServerError)
		return
	}
	bounds := BucketBounds()
	milliseconds := make([]int64, 0, len(bounds))
	for _, bound := range bounds {
		milliseconds = append(milliseconds, bound.Milliseconds())
	}
	w.Header().Set("Content-Type", "application/json")
	_ = json.NewEncoder(w).Encode(Snapshot{
		Component:     s.component,
		TimeUs:        time.Now().UnixMicro(),
		CPUUs:         cpu.Microseconds(),
		MemoryBytes:   memory,
		Schedulers:    runtime.GOMAXPROCS(0),
		CPUModel:      model,
		DelayBoundsMs: milliseconds,
		Cameras:       s.meter.Snapshot(),
	})
}

func clock(w http.ResponseWriter, _ *http.Request) {
	_, _ = w.Write(strconv.AppendInt(nil, time.Now().UnixMicro(), 10))
}

func (s *Server) start() http.HandlerFunc {
	requests := make(chan struct{}, 1)
	requests <- struct{}{}
	return func(w http.ResponseWriter, _ *http.Request) {
		select {
		case <-requests:
			close(s.started)
			w.WriteHeader(http.StatusAccepted)
		default:
			http.Error(w, "already started", http.StatusConflict)
		}
	}
}
