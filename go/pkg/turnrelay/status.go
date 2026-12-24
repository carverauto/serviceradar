package turnrelay

import (
	"encoding/json"
	"net/http"
	"os"
	"time"
)

// Status is the document core collects from GET /status. Every counter starts
// at zero with the process; StartedAt tells a restart from a counter that
// stood still.
type Status struct {
	// Instance is the host name, which in Kubernetes is the pod name. Core names
	// the relay with it in alerts.
	Instance           string          `json:"instance"`
	StartedAt          time.Time       `json:"started_at"`
	Ready              bool            `json:"ready"`
	Draining           bool            `json:"draining"`
	Allocations        int             `json:"allocations"`
	RelayPorts         relayPortStatus `json:"relay_ports"`
	ClientUDP          udpStatus       `json:"client_udp"`
	RelayUDP           udpStatus       `json:"relay_udp"`
	ClientTCP          tcpStatus       `json:"client_tcp"`
	AuthRejected       uint64          `json:"auth_rejected"`
	PermissionsRefused uint64          `json:"permissions_refused"`
	Media              mediaStatus     `json:"media"`
	// CPU is null without cgroup v2.
	CPU *cpuStatus `json:"cpu"`
}

// udpStatus describes one class of UDP sockets.
type udpStatus struct {
	socketTotals

	Sockets       int          `json:"sockets"`
	ReceiveBuffer bufferStatus `json:"receive_buffer"`
	SendBuffer    bufferStatus `json:"send_buffer"`
}

func (s *Server) buffers(granted socketMemory) (receive, send bufferStatus) {
	return bufferStatus{Requested: s.config.ReceiveBuffer, Granted: granted.receiveBuffer},
		bufferStatus{Requested: s.config.SendBuffer, Granted: granted.sendBuffer}
}

// Status returns the current figures.
func (s *Server) Status() Status {
	ports, relayTotals, relayMemory := s.relay.status()

	relayUDP := udpStatus{socketTotals: relayTotals, Sockets: ports.InUse}
	relayUDP.ReceiveBuffer, relayUDP.SendBuffer = s.buffers(relayMemory)

	clientUDP := udpStatus{Sockets: len(s.clientSockets)}

	var clientMemory socketMemory

	for _, socket := range s.clientSockets {
		memory, err := memoryOf(socket.UDPConn)
		if err == nil {
			clientMemory = memory
		}

		clientUDP.add(&socket.counters, memory.drops)
	}

	clientUDP.ReceiveBuffer, clientUDP.SendBuffer = s.buffers(clientMemory)

	status := Status{
		Instance:           s.instance,
		StartedAt:          s.startedAt,
		Ready:              s.ready(),
		Draining:           s.relay.draining.Load(),
		Allocations:        s.turn.AllocationCount(),
		RelayPorts:         ports,
		ClientUDP:          clientUDP,
		RelayUDP:           relayUDP,
		ClientTCP:          s.clients.status(),
		AuthRejected:       s.credentials.rejected.Load(),
		PermissionsRefused: s.permissionsRefused.Load(),
		Media:              s.destinations.status(),
	}

	if contents, err := os.ReadFile(cgroupCPUStat); err == nil {
		if cpu, err := parseCPUStat(contents); err == nil {
			status.CPU = &cpu
		}
	}

	return status
}

// ready is true once the media pods resolved for the first time, and stays
// true: a relay that loses DNS or drains still serves its viewers.
func (s *Server) ready() bool {
	return s.destinations.current.Load() != nil
}

// handler serves the cluster-only port. It has no authentication and holds no
// secret, address or user; only the cluster may reach it.
func (s *Server) handler() http.Handler {
	mux := http.NewServeMux()

	mux.HandleFunc("GET /healthz", func(w http.ResponseWriter, _ *http.Request) {
		w.WriteHeader(http.StatusOK)
	})
	mux.HandleFunc("GET /readyz", func(w http.ResponseWriter, _ *http.Request) {
		if !s.ready() {
			w.WriteHeader(http.StatusServiceUnavailable)
			return
		}

		w.WriteHeader(http.StatusOK)
	})
	mux.HandleFunc("GET /status", func(w http.ResponseWriter, _ *http.Request) {
		w.Header().Set("Content-Type", "application/json")

		if err := json.NewEncoder(w).Encode(s.Status()); err != nil {
			s.log.Debug("status not delivered", "error", err)
		}
	})

	return mux
}
