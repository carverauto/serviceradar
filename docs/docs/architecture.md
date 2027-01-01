---
sidebar_position: 6
title: Architecture
---

For SPIRE compatibility and upgrade guidance, see [Migrating off SPIRE](./migrating-off-spire.md).

# Architecture

ServiceRadar is an IT operations and network management platform -- covering network
monitoring, observability, and security analytics -- built on an Elixir/ERTS control plane
and a single Go edge agent. The agent runs collectors and sandboxed Wasm plugins, then
streams results to the platform over mTLS gRPC.

This page stays high-level on purpose. It aims to give you the correct mental model before you dive into specific protocol or deployment docs.

## High-Level System Diagram

```mermaid
flowchart TB
  User([User / Browser])

  subgraph Core["Core Platform (Kubernetes or Docker Compose)"]
    Ingress["Edge proxy (Ingress/Caddy)"]
    Web["web-ng (Phoenix LiveView)<br/>SRQL embedded (Rustler/NIF)"]
    CoreSvc["core (serviceradar_core)<br/>control plane + STATE_V1 owners"]
    Writer["serviceradar-telemetry-writer (Rust)<br/>sole JetStream telemetry writer"]
    GW["agent-gateway (Elixir)"]

    NATS["NATS JetStream"]

    DB["CNPG (Postgres + Timescale + AGE)"]
    DgraphDB["Dgraph (topology graph)"]

    TURN["TURN relay (Go, optional)<br/>WebRTC live media"]
  end

  subgraph Edge["Edge Site / Monitored Network"]
    Agent["serviceradar-agent (Go)<br/>collectors + embedded engines + wazero plugins"]
  end

  User -->|HTTPS| Ingress --> Web
  User <-->|WebRTC media via TURN<br/>UDP/TCP 3478, TLS 5349| TURN
  TURN <-->|relayed media, in-cluster| CoreSvc

  Agent <-->|mTLS gRPC<br/>streaming, chunking, control stream| GW
  GW <-->|ERTS/RPC/PubSub| CoreSvc
  Web <-->|ERTS/RPC/PubSub| CoreSvc

  %% Bulk ingestion
  NATS --> Writer --> DB

  CoreSvc --> DB
  Web --> DB

  CoreSvc --> DgraphDB
  Web --> DgraphDB
```

Topology spans two stores: mapper evidence stays in CNPG, and Dgraph is the
only traversal graph. Apache AGE no longer receives topology writes. See
[Network Topology](./network-topology.md).

## Control Plane (ERTS Cluster)

The core platform is an ERTS cluster of:

- `core`: APIs, orchestration, ingestion, and persistence. The control-plane OTP
  application is `serviceradar_core`; the `core` service runs it via the
  `serviceradar_core_elx` wrapper, which enables cluster mode and schedulers but
  starts no duplicate children of its own.
- `web-ng`: UI and HTTP API surface; SRQL is embedded via Rustler/NIF
- `agent-gateway`: edge ingress (agent connectivity and ingestion)

These components use Erlang distribution for internal RPC and PubSub. For
Kubernetes transport settings, see the
[distribution TLS runbook](https://github.com/carverauto/serviceradar/blob/staging/docs/agent-runbooks.md#kubernetes-erlang-distribution-tls).

## Edge Agent

`serviceradar-agent` is the single edge runtime. It connects outbound to `agent-gateway` and:

- runs built-in collectors and engines (for example sync integrations, SNMP polling, discovery/mapping, mDNS)
- executes sandboxed Wasm plugins using `wazero`
- delivers durable results as edge records over a gRPC stream, and status summaries over unary `PushStatus`
- participates in a bidirectional control stream for control-plane signaling

See [Edge Model](./edge-model.md). Edge records are spooled on the agent's disk,
verified by `agent-gateway`, stored in JetStream (or permanently rejected
into the agent's local quarantine) and, from the primary stream, projected once
by the Rust telemetry writer (`rust/telemetry-writer`) with CNPG control-plane
state handoffs routed through Core's `STATE_V1` owners (Elixir EventWriter
ingestion is retired); see [Durable Edge Records](./durable-edge-records.md).

## Live Media (WebRTC) And The TURN Relay

Camera live view can play over WebRTC. The sending peer is an ExWebRTC peer in
`core` (the `serviceradar_core_elx` release). `web-ng` relays WebRTC signaling
and serves the viewer's status and media WebSocket.
A browser outside the cluster cannot reach that peer directly, so the chart can
deploy an optional TURN relay. The browser allocates a relay address on it, and
core sends the video to that address:

```mermaid
sequenceDiagram
  participant B as Browser
  participant W as web-ng
  participant C as core (ExWebRTC peer)
  participant T as TURN relay
  B->>W: POST camera relay webrtc/session
  W->>C: create viewer session (ERTS RPC, STUN-only ICE list)
  C->>C: bind one media port for this viewer
  C-->>W: SDP offer, returned before ICE gathering finishes
  W->>W: mint browser TURN credential for this viewer
  W-->>B: offer + ice_servers + remote_ice_candidates so far
  B->>W: answer, browser candidates, and GET polls for late ones
  W-->>B: gathered remote_ice_candidates (at most 64)
  B->>B: addIceCandidate, which installs the TURN permission
  B->>T: allocate relay (gateway or load balancer)
  W->>C: forward answer and browser candidates
  C->>T: video from the media port to the browser's relay address
  T-->>B: relayed video
```

Credentials are short-lived TURN REST HMAC credentials minted per viewer by the
shared ICE credential provider from a shared secret that web-ng and the TURN
relay mount. Core mounts it, and allocates a relay address of its own, only for
TURN servers outside the cluster. For playback during negotiation and fallback, see [WebRTC TURN Relay](./webrtc-turn-relay.md).

## Notification Availability And The Failure Domain

Notification availability is bounded by `core` availability, deliberately and by
construction.

The alert engine runs in `core`. A `core` outage therefore means there are no
alerts to notify about, so there is nothing an independently available delivery
path could deliver. Building notification delivery to survive a `core` outage
would be a high-availability story with no engine behind it.

This matters because of a distinction that is easy to lose. A notification
channel can be routed through a `serviceradar-agent` inside a customer network
(`execution_route: edge_agent`), and that looks like an availability feature. It
is not one. Agent routing exists for **egress locality** - so a notification
leaves from inside the customer's own network, reaching a destination the control
plane cannot see - and an agent-routed channel still depends on `core` to decide
that a notification should be sent at all.

A genuine high-availability answer requires an edge-resident rule engine, which
ServiceRadar does not have and which would be a different design. Until then,
plan `core` availability as the availability of alerting itself.

## Bulk Telemetry Pipeline (NATS JetStream)

Collectors (including `serviceradar-flow-collector`, `serviceradar-bmp-collector`,
`serviceradar-log-collector` with embedded OTel, and `serviceradar-gnmi-collector`)
publish bulk telemetry into JetStream (commonly the `events`, `flows`,
`ARANCINI_CAUSAL`, and `metrics` streams) using `rust/jetstream-push` on
single-threaded per-core `LocalSet` publishers. The platform runs:

- `rust/telemetry-writer` (`serviceradar-telemetry-writer`), the sole live
  JetStream telemetry writer, pulling from JetStream and writing exclusively to
  StarRocks when enabled, or CNPG when StarRocks is disabled (NetFlow/sFlow/IPFIX
  and exposure intelligence require StarRocks). Its logs consumer also promotes
  logs that match an event rule into OCSF events as it stores them. New
  JetStream telemetry transforms and sinks belong in
  `rust/telemetry-writer/src/transforms/`.
- Core (`serviceradar_core`) stream/consumer reconcilers and `STATE_V1` state
  owners (`ServiceRadar.TelemetryWriter.StateOwners`) for CNPG control-plane
  state handoffs (inventory, alerts, and the edge-record ledger). Elixir
  `EventWriter` ingestion (its Broadway pipelines and supervisor) is retired.

For streaming network telemetry (`serviceradar-gnmi-collector`), `core` projects
desired target assignments into NATS KV (`serviceradar-gnmi-desired`, mirrored
from hub to `local-leaf` sites) while collector HA replicas coordinate via
local 128-block fenced leases (`gnmi_block_leases`) and redeem short-lived
credential grants into RAM over `serviceradar.control.gnmi.credentials.redeem`.
See [Data Pipeline](./data-pipeline.md) and [gNMI Streaming Telemetry](./gnmi.md).

### Kubernetes HA Profile

The Helm chart defaults stay conservative, but a validated Kubernetes HA profile
runs the control plane and ingest workers with multiple replicas. For the
queue-backed services, the HA pattern is shared JetStream streams and shared
durable pull consumers rather than local singleton disk state. See
[Helm Configuration](./helm-configuration.md) for replica counts and JetStream
sizing.

## Identity And TLS

- Deployment-managed mTLS is the supported identity model. For legacy installations, see [Migrating off SPIRE](./migrating-off-spire.md).
- Docker Compose uses mTLS bootstrapping (cert generation + distribution via volumes).

See [TLS / mTLS](./tls-security.md).
