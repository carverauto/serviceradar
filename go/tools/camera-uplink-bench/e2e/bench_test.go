// Package e2e_test runs the uplink bench at a small size: the shipped gateway and
// core releases as separate nodes over TLS distribution, and the bench binary for
// everything else. Its numbers say nothing about capacity.
package e2e_test

import (
	"encoding/json"
	"errors"
	"os"
	"os/exec"
	"path/filepath"
	"testing"

	"github.com/stretchr/testify/require"

	"github.com/carverauto/serviceradar/go/tools/camera-uplink-bench/verdict"
)

const (
	loopback    = "127.0.0.1"
	gatewayName = "uplink-gateway"
	agentID     = "uplink-agent-0"
	coreNode    = "serviceradar_core@127.0.0.1"
)

// installation is what the images hold, unpacked once for all runs.
type installation struct {
	bench, gateway, core, assets, libraries string
}

func install(t *testing.T) installation {
	t.Helper()
	root := t.TempDir()
	launcher := runfile(t, "LAUNCHER")
	release := func(variable, name string) string {
		dir := filepath.Join(root, name)
		unpack(t, runfile(t, variable), dir)
		// The images replace the release's shell script with this program.
		program := filepath.Join(dir, "bin", name)
		content, err := os.Open(launcher)
		require.NoError(t, err)
		defer func() { _ = content.Close() }()
		require.NoError(t, os.Remove(program))
		writeFile(t, program, content, 0o755)
		return program
	}
	i := installation{
		bench:   runfile(t, "BENCH"),
		gateway: release("GATEWAY_RELEASE", "serviceradar_agent_gateway"),
		core:    release("CORE_RELEASE", "serviceradar_core_elx"),
	}
	unpack(t, runfile(t, "ASSETS"), root)
	i.assets = filepath.Join(root, "bench-assets")
	unpack(t, runfile(t, "OPENSSL"), root)
	i.libraries = filepath.Join(root, "app", "openssl", "lib")
	return i
}

// scenario is one run with its own nodes, certificates and ports.
type scenario struct {
	installation
	dir, pki string
}

func newScenario(t *testing.T, i installation) *scenario {
	t.Helper()
	s := &scenario{installation: i, dir: t.TempDir()}
	port := freePort(t)
	startProcess(t, "pki", os.Environ(), i.bench, "pki", "-listen", loopback+":"+port)
	s.pki = "http://" + loopback + ":" + port
	return s
}

func (s *scenario) fetch(t *testing.T, role, name string) string {
	t.Helper()
	out := filepath.Join(s.dir, role)
	output, err := exec.CommandContext(t.Context(), s.bench, "fetch", "-pki", s.pki, "-role", role, "-name", name,
		"-hosts", name+","+loopback, "-out", out, "-copy", s.assets).CombinedOutput()
	require.NoError(t, err, "%s", output)
	return out
}

func url(port string) string { return "http://" + loopback + ":" + port }

// node starts a release the way k8s/gateway.yaml and k8s/core.yaml do.
func (s *scenario) node(t *testing.T, program, certs, nodeName, script string, extra ...string) *process {
	t.Helper()
	return startProcess(t, script, append([]string{
		"HOME=" + s.dir,
		"RELEASE_TMP=" + certs + "/tmp",
		"PATH=/usr/bin:/bin",
		"LD_LIBRARY_PATH=" + s.libraries,
		"RELEASE_NODE=" + nodeName,
		"RELEASE_MODE=interactive",
		"RELEASE_BOOT_SCRIPT=start_clean",
		"RELEASE_SYS_CONFIG=" + certs + "/sys",
		"SPIFFE_CERT_DIR=" + certs,
		"GATEWAY_CERT_DIR=" + certs,
		"ENABLE_TLS_DIST=true",
		"ELIXIR_ERL_OPTIONS=-eval application:ensure_all_started(elixir),'Elixir.Code':require_file(<<\"" +
			certs + "/bench/" + script + "\">>).",
	}, extra...), program, "start")
}

// product starts core and gateway and returns the gateway's gRPC address and the
// stats URLs of both.
func (s *scenario) product(t *testing.T, coreEnv ...string) (address, gatewayStats, coreStats string) {
	t.Helper()
	epmdPort, grpcPort, gatewayPort, corePort := freePort(t), freePort(t), freePort(t), freePort(t)
	epmds, err := filepath.Glob(filepath.Join(filepath.Dir(s.core), "..", "erts-*", "bin", "epmd"))
	require.NoError(t, err)
	require.Len(t, epmds, 1)
	// The releases would start their own and leave it behind.
	epmd := "ERL_EPMD_PORT=" + epmdPort
	startProcess(t, "epmd", []string{epmd}, epmds[0])

	coreEnv = append(coreEnv, epmd, "UPLINK_STATS_PORT="+corePort)
	core := s.node(t, s.core, s.fetch(t, "core", "uplink-core"), coreNode, "core_node.exs", coreEnv...)
	certs := s.fetch(t, "gateway", gatewayName)
	gateway := s.node(t, s.gateway, certs, "serviceradar_agent_gateway@127.0.0.1", "gateway_node.exs",
		epmd, "UPLINK_STATS_PORT="+gatewayPort, "UPLINK_CORE_NODE="+coreNode, "GATEWAY_GRPC_PORT="+grpcPort,
		"UPLINK_PROTO_DIR="+certs+"/bench/camera_media_prototype_ex")
	core.waitReady(t)
	gateway.waitReady(t)
	return loopback + ":" + grpcPort, url(gatewayPort), url(corePort)
}

func (s *scenario) uplink(t *testing.T, command, gateway string, args ...string) (stats string) {
	t.Helper()
	port := freePort(t)
	startProcess(t, command, os.Environ(), s.bench, append([]string{
		command, "-gateway", gateway, "-cert-dir", s.fetch(t, "agent", agentID), "-agent-id", agentID,
		"-stats", loopback + ":" + port,
	}, args...)...).waitReady(t)
	return url(port)
}

func (s *scenario) rtsp(t *testing.T, cameras string) (address, stats string) {
	t.Helper()
	port, statsPort := freePort(t), freePort(t)
	startProcess(t, "rtsp", os.Environ(), s.bench, "rtsp", "-listen", loopback+":"+port, "-stats", loopback+":"+statsPort,
		"-cameras", cameras).waitReady(t)
	return loopback + ":" + port, url(statsPort)
}

// measure runs the measuring job and returns its summary. Only the numbers the
// caller checks matter here: a shared build machine may miss the delay limits.
func (s *scenario) measure(t *testing.T, args ...string) verdict.Summary {
	t.Helper()
	command := exec.CommandContext(t.Context(), s.bench, append([]string{"measure", "-settle", "1s", "-warmup", "6s"}, args...)...)
	command.Stderr = os.Stderr
	output, err := command.Output()
	var exit *exec.ExitError
	if !errors.As(err, &exit) {
		require.NoError(t, err)
	}
	t.Logf("summary: %s", output)
	var summary verdict.Summary
	require.NoError(t, json.Unmarshal(output, &summary))
	return summary
}

func number(t *testing.T, summary *verdict.Summary, name string) verdict.Number {
	t.Helper()
	for _, candidate := range summary.Numbers {
		if candidate.Name == name {
			return candidate
		}
	}
	require.Failf(t, "number is missing", "%s", name)
	return verdict.Number{}
}

// requireMedia checks that every healthy camera arrived complete and at its rate.
func requireMedia(t *testing.T, summary *verdict.Summary) {
	t.Helper()
	for _, name := range []string{"cameras_received", "frames_lost", "frames_repeated", "slowest_camera"} {
		require.Equal(t, verdict.Pass, number(t, summary, name).Verdict, name)
	}
	// Judged at all means that the frames' own times were read back.
	require.NotEqual(t, verdict.Inconclusive, number(t, summary, "delay_p99").Verdict)
	require.Positive(t, number(t, summary, "delay_p99").Value)
}

func TestUplinkBench(t *testing.T) {
	i := install(t)

	t.Run("stream media through gateway and core", func(t *testing.T) {
		s := newScenario(t, i)
		gateway, gatewayStats, coreStats := s.product(t)
		generator := s.uplink(t, "generate", gateway, "-cameras", "10", "-profile", "mixed", "-streams-per-connection", "4")
		summary := s.measure(t, "-driver", generator, "-gateway", gatewayStats, "-receiver", coreStats,
			"-cameras", "10", "-profile", "mixed", "-window", "40s")
		requireMedia(t, &summary)
		// Ten mixed cameras are 40 Mb/s.
		require.InDelta(t, 0.04, number(t, &summary, "media_rate").Value, 0.004)
		require.Positive(t, number(t, &summary, "G1_gateway_cpu_per_stream").Value)
		require.Positive(t, number(t, &summary, "G3_gateway_memory_per_stream").Value)
		require.Positive(t, number(t, &summary, "G5_cluster_round_trip_p99").Value)
		require.Len(t, summary.Hosts, 3)
	})

	t.Run("blocked streams", func(t *testing.T) {
		s := newScenario(t, i)
		gateway, gatewayStats, coreStats := s.product(t, "UPLINK_BLOCK_AFTER_FRAMES=25")
		generator := s.uplink(t, "generate", gateway, "-cameras", "10", "-blocked-every", "5")
		summary := s.measure(t, "-driver", generator, "-gateway", gatewayStats, "-receiver", coreStats,
			"-cameras", "10", "-window", "10s")
		requireMedia(t, &summary)
		blocked := 0
		for _, camera := range summary.Cameras {
			if camera.Blocked {
				blocked++
				require.Zero(t, camera.Received, "camera %d", camera.Camera)
			}
		}
		require.Equal(t, 2, blocked)
	})

	t.Run("upload media for comparison", func(t *testing.T) {
		s := newScenario(t, i)
		gateway, gatewayStats, coreStats := s.product(t)
		// More than today's limit of 16 sessions per agent.
		generator := s.uplink(t, "generate", gateway, "-cameras", "18", "-mode", "upload")
		summary := s.measure(t, "-driver", generator, "-gateway", gatewayStats, "-receiver", coreStats,
			"-cameras", "18", "-upload", "-window", "10s")
		requireMedia(t, &summary)
	})

	t.Run("agent with rtsp cameras", func(t *testing.T) {
		s := newScenario(t, i)
		gateway, gatewayStats, coreStats := s.product(t)
		cameras, source := s.rtsp(t, "4")
		agent := s.uplink(t, "agent", gateway, "-cameras", "4", "-rtsp", cameras)
		summary := s.measure(t, "-driver", agent, "-source", source, "-gateway", gatewayStats, "-receiver", coreStats,
			"-cameras", "4", "-agent", "-window", "10s")
		requireMedia(t, &summary)
		require.Positive(t, number(t, &summary, "G4_agent_cpu").Value)
	})

	t.Run("generator alone", func(t *testing.T) {
		s := newScenario(t, i)
		port, stats := freePort(t), freePort(t)
		startProcess(t, "sink", os.Environ(), s.bench, "sink", "-listen", loopback+":"+port,
			"-stats", loopback+":"+stats, "-cert-dir", s.fetch(t, "gateway", gatewayName)).waitReady(t)
		generator := s.uplink(t, "generate", loopback+":"+port, "-cameras", "4", "-profile", "aligned")
		summary := s.measure(t, "-driver", generator, "-receiver", url(stats),
			"-cameras", "4", "-profile", "aligned", "-window", "10s")
		requireMedia(t, &summary)
	})

	t.Run("rtsp server alone", func(t *testing.T) {
		s := newScenario(t, i)
		cameras, source := s.rtsp(t, "4")
		port := freePort(t)
		startProcess(t, "rtsp-read", os.Environ(), s.bench, "rtsp-read", "-rtsp", cameras, "-cameras", "4",
			"-stats", loopback+":"+port)
		summary := s.measure(t, "-driver", url(port), "-source", source, "-receiver", url(port),
			"-cameras", "4", "-window", "10s")
		requireMedia(t, &summary)
	})
}
