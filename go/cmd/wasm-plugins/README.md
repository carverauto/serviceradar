# WASM Plugins

Use TinyGo to compile deployable plugins to WebAssembly and `serviceradar-cli`
to publish them to a ServiceRadar instance.

For the [Synology DSM package discovery preview](synology/README.md), use
its isolated Bazel verification instructions. Do not publish the preview.

## Prerequisites

- **Go** at the version required by the plugin's `go.mod` and, when present, `go.work` for tests and the standard-build stub
- **TinyGo** — required to compile `plugin.wasm`; install from <https://tinygo.org/getting-started/install/>
- **serviceradar-cli** — the CLI tool used to publish plugins to an instance

## Build

Each plugin lives in its own subdirectory. Using `starlink` as the canonical example:

```sh
cd go/cmd/wasm-plugins/starlink
tinygo build -o plugin.wasm -target=wasi -gc=conservative -scheduler=none -no-debug ./
```

Run the tests (uses the standard Go toolchain, not TinyGo):

```sh
go test ./...
```

The AXIS, ONVIF, generic RTSP and UniFi Protect plugins share the H.264 receiver
in `internal/camerartsp`. Run Go commands inside the plugin directory with
workspace discovery enabled. Each plugin's `go.work` includes the receiver and
uses that plugin's vendored SDK. Use `go work vendor` when updating dependencies.
The `//build/wasm_plugins:plugin_runtime_test` target exercises the four compiled
plugins with packet loss and fragmented RTSP input.

## Publish

```sh
serviceradar-cli plugin publish --instance <instance-url> --wasm plugin.wasm --yes
```

Replace `<instance-url>` with the URL of your ServiceRadar instance.

## Plugins

| Directory | What it monitors |
|---|---|
| `alienvault-otx` | AlienVault OTX threat-intelligence indicators |
| [`asterisk`](asterisk/README.md) | Asterisk PBX signaling and management endpoints |
| `awx` | Ansible AWX / Automation Controller — job inventory sync |
| `axis` | Axis network cameras — stream health and device signals |
| `dusk-checker` | Dusk network node liveness and peer health |
| `http-synthetic-journey` | Multi-step HTTP synthetic journeys — per-step waterfall timings, TLS posture, and assertions |
| `netbox` | NetBox DCIM/IPAM — inventory sync |
| `onvif` | ONVIF Profile S/T IP cameras — SOAP discovery, profiles, and RTSP relay |
| `opentext-nom` | [OpenText NOM](opentext-nom/README.md) inventory, interface checks and NCM |
| `proxmox` | Proxmox VE — VM, container, and node metrics |
| `rtsp-camera` | Generic RTSP/RTSPS IP cameras and multi-path RTSP servers — stream discovery, health, and relay |
| `sample-northbound` | Reference northbound plugin showing the integration skeleton |
| `starlink` | Starlink satellite terminals — throughput, latency, GPS, and alerts |
| `unifi-protect` | UniFi Protect — camera streams and motion events |

## TinyGo WASI constraint: lazy-initialize global maps

TinyGo's WASI target suppresses `_start`, so global map literals are never
executed. **Do not initialize maps at the `var` declaration level.** Instead,
initialize them on first use inside a dedicated `init` function called from your
plugin entry point.

See `starlink/telemetry.go` — `initMetricMaps()` — for the canonical pattern:

```go
var terminalMetrics map[string]metricSpec

func initMetricMaps() {
    if terminalMetrics != nil {
        return
    }
    terminalMetrics = map[string]metricSpec{
        // ...
    }
}
```

Call `initMetricMaps()` (or your equivalent) at the top of the function that
first needs the map. This works identically under both TinyGo/WASI and the
standard Go toolchain used for tests.

The same applies to any package-level value whose initializer calls a function
the TinyGo build-time interpreter cannot evaluate, such as `fmt.Errorf`: it is
left for `_start` and stays zero. An error sentinel declared that way is `nil`,
so `return nil, errSentinel` reports success. Declare sentinels as constants of
a string-based error type instead (see `errAWXRequestFailed` in `awx/main.go`).
Native `go test` runs every initializer and cannot catch this;
`//build/wasm_plugins:plugin_runtime_test` runs built plugins without `_start`.
