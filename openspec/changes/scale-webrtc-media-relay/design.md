# Design: scale the WebRTC media relay and media path

## Context
`add-webrtc-turn-relay` gave camera viewers a TURN relay: a stock eturnal server, one
replica, both WebRTC peers allocated on it. Production use shows receive-buffer drops
on its client port while its CPU is mostly idle. This design removes the cause, then
makes the relay redundant. Removing the relay from most viewers' path is future work.

Load on the relay follows **concurrent viewers x bitrate**, not the number of cameras.
A very large camera estate with few viewers needs little relay. A video wall needs
much.

## What is wrong today

```
double hop (today)
  core-elx --ChannelData--> :3478 [one socket, one reader] --> relay port A
     relay port A --> relay port B (same pod) --> :3478 --> gateway --> browser

single hop (opt-in in slice 1, the only mode from slice 2)
  core-elx media socket --> relay port B (one socket per viewer) --> :3478 --> gateway --> browser
```

Verified in the source of the `stun` 1.2.23 library that eturnal uses:

- `stun_acceptor` opens one UDP socket per listener with a fixed 1 MiB buffer, and one
  process receives, decodes and dispatches every datagram.
- The kernel charges about 2.3 KB of buffer for a 1000-byte datagram, and doubles the
  requested size. The buffer therefore holds about 900 packets, which is one to two
  keyframes. A second camera's keyframe in the same few milliseconds is lost.
- Each allocation has its own process and its own relay socket with the same 1 MiB.

So the shared port is the bottleneck only for traffic *into* it. In the double hop all
media enters there. In the single hop media enters through each viewer's own relay
socket, and port 3478 receives only small control and feedback packets.

## Benchmark

Synthetic load: every viewer gets 30 frames per second, one 600-packet keyframe per
second and 10-packet frames otherwise, 1000-byte payloads: 890 packets/s, 7.1 Mbit/s.
Limit: the last step with at most 0.1% loss. Two CPUs per server, 8 s per step, three
repeats for each server except where noted, one server at a time on a shared node.

| Server | Double hop, viewers | Single hop, viewers | Drops at the limit |
| --- | --- | --- | --- |
| eturnal 1.12.3, stock | 5, 5, 10 | 40*, 70, 70 | client port (double), relay sockets (single) |
| eturnal, 1 reader, 8 MiB (2 repeats) | 30, 30 | - | client port |
| eturnal, 4 readers, 1 MiB (2 repeats) | 10, 10 | - | client port |
| eturnal, 4 readers, 8 MiB | 10*, 30, 40 | 80, 70*, 80 | client port, relay sockets |
| coturn 4.19.2, 2 relay threads, 8 MiB | 40, 70, 60 | 120+, 120+, 120+ | client port |
| `pion/turn` 4.1.4, 2 listeners, 8 MiB (2 repeats) | 70, 80 | 120+, 120+ | client port |

`*` other work on the node took CPU from the run. `120+` is the highest step tried:
107,000 packets/s and 855 Mbit/s at 1.7 to 1.9 CPUs. p99 added delay there was 90 to
160 ms for `pion/turn` and 250 to 630 ms for coturn, so 100 is a more honest rating for
both. A run without a server lost nothing at 200 viewers.

What else the runs showed:

| Question | Result |
| --- | --- |
| Do more readers alone fix it? | No. With the 1 MiB buffer 4 readers reach 10. The bigger buffer brings most of the gain. |
| Does pacing help the stock server? | Double hop: from 5-10 to 20. Single hop: no gain (60). |
| 2000-packet keyframes, single hop | Stock loses from 5 viewers, also with pacing, because one keyframe exceeds the fixed relay-socket buffer. `pion/turn` with 8 MiB: no loss at 30, the highest step. |
| Ten viewers per camera, keyframes in the same instant, double hop | Stock loses at 10 viewers*. coturn holds 20*, `pion/turn` 40. One run each. |
| More CPU for eturnal | Clean single-hop run with 4 CPUs: 80 viewers against 70 with 2. The stock server barely gains from CPUs. Most 4-CPU runs of the others were disturbed and prove nothing. |
| Default Envoy UDP proxy in front, unpaced | **5 to 18% loss, 12% with a single viewer.** The TURN server dropped nothing; Envoy's sockets did. |
| The same with paced senders | 0 to 8% loss, not stable |

Limits of the method: client, server and proxy on one node, so no network card and no
real network; synthetic RTP; a shared node with CPU steal in some runs. Use the numbers
to compare servers, not to promise capacity.

## Decisions

### 1. Single hop first
core-elx sends from an ordinary UDP socket to the browser's relay address. It does not
allocate on the chart-managed server.

- core-elx binds viewer sockets in a configured range (`ice_port_range` exists in the
  locked `ex_webrtc`; our viewer pipeline does not pass it yet). One viewer uses one
  port per local address in every `ex_ice` version we checked, so the range limits
  viewers per pod. Viewers cannot share a port.
- An external relay (Cloudflare, or a TURN server outside the cluster) cannot reach a
  private pod address. There core-elx still allocates.
- Slice 1 is opt-in through `webrtc.turnServer.singleHop`, default false, for clusters
  that enforce NetworkPolicy. With it off nothing changes, including peer credentials
  and rendering.
- Slice 2 replaces the stock server with a relay that refuses its own address as a
  destination. That removes the double hop, the `singleHop` value and peer credentials
  for the chart-managed server. Slice 3 adds replicas only after that.

**Why this must come before replicas.** With two allocations per viewer, the browser's
half and core-elx's half are balanced independently. With three replicas they land on
different pods in two of three cases. Each server admits only its own pod address as a
peer, so those viewers get no media. Admitting the other replicas would only hide the
second crossing and widen what a credential can reach.

### 2. Peer policy without knowing pod addresses
Today the server refuses all private peers except itself. Single hop must admit
media pods, whose addresses are not known when the chart renders.

Slice 1, with the stock server and `singleHop` on: admit an operator-declared `mediaPeerCIDRs` and let a
NetworkPolicy restrict the TURN pods' egress to UDP on the media port range of pods
with the media label. The policy is rendered even when chart-wide policy is off. The
pod tests at start that a forbidden destination is unreachable and stays not ready if
it can reach it, because some network plugins ignore NetworkPolicy.

Slice 2, with our server: the relay also checks every destination itself, address and
port, against the media pods it resolves from a headless Service. The NetworkPolicy
stays as the second layer. The stock servers check addresses only, not ports.

The policy admits DNS in `kube-system`. Where the cluster resolves names elsewhere, such
as through a node-local cache, `webrtc.turnServer.dnsCIDRs` names those servers, because a
relay without DNS never becomes ready. A relay on the host network would share its address
with media pods there, which it refuses, so rendering `hostNetwork` for the relay or for
core fails.

**Upgrade.** `singleHop`, `mediaPeerCIDRs`, `deniedPeerCIDRs`, `maxPermissions` and the
relay's own `image` value are gone. While the relay is enabled, rendering fails if one is
still set and names it: ignoring `singleHop: false` would hide that the double hop is gone,
and ignoring `image` would silently leave a private mirror. Installs without the
chart-managed relay render as before.

The relay already rolls with `maxUnavailable: 0` and `maxSurge: 1` in slice 2, with one
replica. The new pod is ready only when it finds a media pod, so the old one serves until
core of the same release runs.

| Threat | Today | After |
| --- | --- | --- |
| Viewer credential used to reach a database or the Kubernetes API | server deny list | exact allow list, plus NetworkPolicy |
| Viewer credential used to send to another viewer's media socket | not possible | possible; ICE integrity, DTLS and SRTP reject it. Flooding is possible, as on any reachable media port; quota per credential |
| Bug in the server's peer check | full pod network reachable | limited by NetworkPolicy to media ports |
| Relaying to internet hosts | allowed | denied |

Kubernetes policies add up: one chart-wide policy that allows same-namespace egress
would undo this. The TURN pods must be excluded from those, and a chart test checks it.

### 3. Our own relay on `pion/turn`
The benchmark leaves two servers that are fast enough, coturn and `pion/turn`.

| | eturnal, patched | coturn | own server on `pion/turn` |
| --- | --- | --- | --- |
| Measured, single hop, 2 CPUs | 70-80 | 120+ | 120+ |
| Several readers, larger buffers | needs our patch, about 40 lines | options | we open the sockets |
| Destination check | address | address | address and port, in our relay socket |
| Follows media pods without restart | config reload | not found | yes |
| Drain | none found | not verified | ours to write |
| Security history | none published for the library | many 2026 advisories, several in the peer check single hop relies on | none published; absence is not proof |
| We maintain | an Erlang patch | nothing, but frequent urgent updates | a small Go service |

Decision: a small Go service on `pion/turn`. Go is already a main language here, the
destination check becomes exact, and drain and counters come with it. The library reads
each listener in its own loop and lets the caller supply every socket, which is all we
need. The benchmark used 4.1.4; the service starts on the current major version and is
measured again.

**How long a credential works.** Expiry stops new allocations at once. A running
allocation may go on for at most 12 hours after the expiry of its credential, because a
credential lives for minutes and a viewer plays for hours. From then on the relay
refuses Refresh, CreatePermission and ChannelBind, and closes the allocation itself at
its next periodic check, so media does not run on until the last granted lifetime ends.
The 12 hours are fixed and not a setting. A viewer that plays longer needs an ICE
restart with a new credential.

**When DNS stops answering.** New permissions end when the last known media pods are
older than the configured limit. Running viewers keep them for one minute more; then
the relay stops relaying to them, because an address may belong to another pod by then.

The eturnal patch is still worth sending upstream, but it is not our path: it helps
the double hop three- to sixfold and gains little in single hop, which is where we go.

### 4. Three replicas by default
Kubernetes defaults, in slice 3:

```yaml
replicas: 3
strategy: { type: RollingUpdate, rollingUpdate: { maxUnavailable: 0, maxSurge: 1 } }
terminationGracePeriodSeconds: 90
topologySpreadConstraints:
  - topologyKey: kubernetes.io/hostname
    maxSkew: 1
    whenUnsatisfiable: DoNotSchedule
    nodeTaintsPolicy: Honor
    matchLabelKeys: [pod-template-hash]
podDisruptionBudget: { maxUnavailable: 1 }
```

Topology spread and not required anti-affinity: with three nodes, anti-affinity leaves
no node for the surge pod and the rollout hangs. Spread with `maxSkew: 1` puts one pod
on each of three nodes, still schedules the surge pod, and still works on one node.
`matchLabelKeys` makes a new revision spread by itself. `nodeTaintsPolicy: Honor` keeps
tainted and cordoned nodes from counting as empty and blocking the third pod.

The replicas share no state. Credentials are HMACs of a shared secret, so any replica
accepts them. Three replicas give redundancy; size them so two can carry the peak.

#### How a client stays on its replica
A TURN allocation belongs to one client address and port. All its datagrams must reach
the pod that created it.

- **Shared gateway, UDP 3478.** Envoy's UDP proxy keeps a session per client address
  and port, and a session keeps its upstream host. Envoy Gateway v1.7 sets neither
  per-packet balancing nor an idle timeout, so Envoy's 60 s default applies. A playing
  viewer sends feedback far more often. No hash policy is needed.
  What this path does not do well is carry bursts; see decision 5.
- **In front of the gateway.** The load balancer must send one flow to one gateway
  pod. kube-proxy does so by connection tracking.
- **Dedicated LoadBalancer Service.** The same connection tracking, one step less.
- **New source port** (NAT rebinding, network change). This is a new flow, and may go
  to another replica. Client-IP affinity would not help: the allocation is tied to the
  old port even on the same pod, and browsers do not support TURN mobility (RFC 8016).
  The recovery is an ICE restart.
- **TCP and TLS clients** hold one connection to one pod.

#### What happens to live allocations when a replica stops
An allocation cannot move. The viewer needs a new one, through an ICE restart. The
camera session, peer connection, DTLS keys and authorization stay.

1. The pod receives SIGTERM. It refuses new allocations, reports `draining`, stays
   ready, and keeps relaying.
2. core-elx sees `draining` when it next collects status. It knows which viewers use
   that pod from the selected remote candidate's address, and restarts ICE for them,
   spread over the drain time. core-elx makes the offers, so it starts the restart.
3. The browser allocates from a new source port and lands on another replica.
4. The pod exits when it is empty or at the deadline.

The path in front decides how smooth this is:

| Path | Flow to a terminating, still ready pod | Result |
| --- | --- | --- |
| LoadBalancer Service with kube-proxy | kept: only entries of endpoints that are not serving are removed | planned move, short gap per viewer |
| Shared gateway | **moved at once**: Envoy Gateway marks the endpoint `DRAINING`, Envoy treats that as unhealthy and opens a new session on another host with the next client datagram | relay path is cut; viewer recovers by ICE restart |
| Killed pod or lost node, any path | lost | recovery by ICE restart after detection |

Consequences:

- Drain time in the relay does not protect viewers behind the shared gateway. The ICE
  restart does. It is therefore part of slice 3 and not an improvement for later.
- `ex_ice` closes its old sockets when it restarts, so even a planned move has a gap
  of a few round trips. A keyframe request after the restart restores the picture.
- Today the player falls back to websocket playback on `disconnected` or `failed`.
  That stays as the last step, after the restart deadline.
- A gateway rollout cuts every UDP session through that gateway pod. The same restart
  covers it.

The length of these gaps has not been measured. Task 3.5 measures them.

#### Docker Compose
One relay. The same image, credentials, buffers and metrics. Its client port is
published; its relay ports are not. It shares one network with the media container
and no other, so Docker's own network separation plays the NetworkPolicy's part.
A relay restart cuts viewers, and ICE restart brings them back.

### 5. The gateway in the media path
The benchmark shows a second drop point that the TURN server's counters cannot show.
Envoy opens one upstream socket per client session with the kernel's default buffer,
about 208 KiB on a common node. That holds about 90 packets. A 600-packet keyframe from
the relay overflows it even with one viewer. In Envoy 1.37 the UDP proxy sets no buffer
size on that socket and reads no option for it. A larger relay does not help here.

- **The shared gateway stays supported**, with paced senders. Pacing is therefore
  required on this path. It is not enough alone: loss remained in our runs.
- **Recommended for media: a dedicated LoadBalancer Service for UDP 3478.** It removes
  a user-space hop and this buffer, and keeps flows to a draining replica. The chart
  offers both; TCP and TLS relay can stay on the shared gateway. The two have different
  external addresses, so the split needs `webrtc.turnServer.udpExternalHostname` for
  the UDP TURN URL; TCP and TLS URLs keep `externalHostname`. It defaults to
  `externalHostname`, and rendering the split without it fails.
- Raising `net.core.rmem_default` on gateway nodes should help, since that socket uses
  the default. It affects every socket on the node. Not measured.
- The gateway's `RcvbufErrors` must be watched next to the relay's drops. Without it an
  operator sees a healthy relay and broken video.

### 6. Loss and load metrics
Public-facing relay pods get no NATS credentials. core-elx collects their status from a
cluster-only port and publishes it through JetStream, one metric batch per relay on
`metrics.timeseries.webrtc.relay.status`. The metrics are named `webrtc.relay.*`. The
status includes the receive buffer the kernel granted, because `net.core.rmem_max`
silently limits the request.

- **Who collects.** The core coordinator, every 30 seconds, so each relay is collected
  once per interval however many core replicas run. The interval is fixed: the alert for
  unknown health counts intervals, and a draining relay has 90 s.
- **Where.** One setting, `SERVICERADAR_WEBRTC_RELAY_STATUS_ADDRESS`, as `host:port`.
  Unset means no collection, no rules and no log lines. The name must resolve to one
  address per relay. In Kubernetes that is a headless Service with
  `publishNotReadyAddresses: true`, so a relay that is not ready stays visible.
- **Identity.** The tag `relay_address` groups a relay's alerts and is known also when it
  does not answer. The tag `pod` is the host name from the status document.
- **Counters** are published as the increase since the last stored document. `started_at`
  tells a restart, after which the relay's whole count is the increase. After a change
  of coordinator the first document is a new starting point.
- **Unknown health.** A relay that does not answer in 5 s with a complete document of at
  most 64 KiB gives `webrtc.relay.health_unknown` 1 and no other figure. If the name does
  not resolve, core asks the last known addresses; if there are none, the name itself is
  reported as unknown.
- **Relays that leave service** get closing samples for 330 s, because an open incident
  closes only on a sample.

Built-in rules, stored with the other alert rules, where operators change them:

| Rule | Fires on 3 samples in 5 minutes with | Why |
| --- | --- | --- |
| `webrtc_relay_receive_drops` | more than 1% of received datagrams dropped, per relay and socket class | a relay within its rating drops at most 0.1%; video suffers visibly from about 1% |
| `webrtc_relay_ports_in_use` | more than 80% of the port range in use | an ICE restart needs new ports before the old ones expire |
| `webrtc_relay_health_unknown` | no readable status | three intervals |

### 7. Future work: direct path and media pool
Not part of this change. Each needs its own change and its own approval.

- **Direct path.** Media pods with a public address serve browsers without the relay,
  which stays as the fallback for restrictive networks. Advertising a public address
  needs `host_to_srflx_ip_mapper` (`ex_ice` 0.14, `ex_webrtc` 0.16) through an upgraded
  or patched `membrane_webrtc_plugin`, and each media pod needs its own public address
  or port range. Such a change must define how relay fallback reaches the media pod
  when private host candidates are withheld, because the chart-managed relay admits
  only private media pod addresses and the media pod then holds no allocation.
- **Media pool.** Camera pipelines and viewers run apart from the control plane, and
  one camera serves viewers on several media pods from one uplink, keeping the
  one-source, one-uplink rule of `add-scalable-camera-recording-plane`.

### 8. SaaS
Each hosted instance stays single-deployment. No instance learns about another. The
relay can be a set of pods per instance, or Cloudflare TURN per instance with that
instance's own key. Three pods per small instance cost memory, not CPU. All options
here are product settings and are not reachable only through Helm values.

## Capacity model

```
relay egress (bit/s)    = V x b x r x h
relay pods              = max(ceil(relay egress / rated egress per pod), 2) + 1
media egress (bit/s)    = V x b
media pods              = ceil(V / rated viewers per media pod) + 1
ingest (bit/s)          = C x b
relay ports per pod     >= 3 x viewers per pod + restart headroom

V  viewer tiles playing at once (users x tiles each)
b  bitrate per tile         r  share of viewers that need the relay
h  crossings: 2 today, 1 with single hop
C  distinct cameras being watched or recorded centrally
```

A browser allocates one relay port per advertised TURN URL (UDP, TCP and TLS), so a
viewer can hold up to three during ICE gathering. An ICE restart opens new allocations
before the old ones expire, so the range also needs headroom for that overlap.

Example with the benchmark's 7.1 Mbit/s tiles, estimate: 1,000 tiles, 20% relayed,
single hop: 200 relayed viewers, 1.4 Gbit/s. At the sizing rating of 30 viewers per CPU,
60 per 2-CPU pod: 4 + 1 = 5 relay pods, each with at least 180 relay ports plus restart
headroom. The same load in the double hop on the stock server at 5 viewers per pod
would need 40 pods, which it cannot run.

| Component | Number | Status |
| --- | --- | --- |
| Relay, single hop, `pion/turn` | 60 viewers or about 53,000 packets/s per CPU without loss, the highest step tried | measured, one node, synthetic |
| Relay rating for sizing | 30 viewers per CPU | estimate, half of measured |
| Media server send path (`ex_webrtc`) | 12 to 27 viewers per CPU | measured once, library only, disturbed node |
| Media pod with real pipelines | unknown | not measured, task 4.1 |

What limits next, in expected order (estimates unless marked):

1. The gateway's per-session buffer (measured), if media stays on the shared gateway.
2. The media server's send path. It needs two to four times the relay's CPU per viewer
   in our runs. Every packet is a message to the viewer's peer process
   and is encrypted per viewer, so cost grows with viewers and not with cameras.
3. One pod per camera: a popular camera cannot exceed one pod without a media pool
   (future work).
4. Network cards: 1,000 tiles at 7 Mbit/s are 7 Gbit/s of egress. Lower-resolution
   streams for walls save more than any server change.
5. Ingest: only watched or centrally recorded cameras upload. Hundreds of thousands of
   cameras are a control-plane load, and a media load only for that share.

## Alternatives rejected
- **Pacing only.** Smaller bursts, same single reader, same second crossing, same one
  replica. Kept, and needed while media crosses the shared gateway.
- **Bigger buffer only.** Helps, and is limited by a node setting operators must raise.
  It hides bursts and not sustained load.
- **Replicas now.** Breaks most relayed viewers, see decision 1.
- **Handing drain to the gateway.** Envoy offers no option to keep UDP sessions on a
  draining host in the version we read.
- **`sessionAffinity: ClientIP`.** Puts every viewer behind one office NAT on one
  replica and does not repair a changed source port.
- **An SFU product.** Solves viewer fan-out and brings its own signaling, rooms and
  authorization. Our fan-out exists; the need is placement and a relay.
- **Cloudflare TURN for everyone.** Already designed and good for hosted instances. It
  bills per gigabyte and is not available to isolated sites.

## Risks
- We own an internet-facing server. The protocol code stays in the library; our part is
  configuration, the destination check, drain and metrics. Fuzzing, no capabilities and
  the egress policy limit the damage of a mistake.
- Clusters without policy enforcement: slice 1 refuses to start in single hop there;
  slice 2 restores them through the relay's own check.
- The shared gateway can hide loss from every relay metric, see decision 5.
- Port exhaustion on core-elx becomes visible as refusals. The metric must exist before
  the range is enforced.

## Decisions by the owner
Approved on 2026-12-23: slices 1 to 3, in this order.

| Decision | Outcome |
| --- | --- |
| Slice 1 | Media crosses the relay once. Opt-in (`webrtc.turnServer.singleHop`) on the stock server, for clusters that enforce NetworkPolicy; the only mode from slice 2. |
| Slice 2 | Own Go service on `pion/turn` replaces the stock server. |
| Slice 3 | Three replicas by default, with automatic ICE restart. 90 s drain, small requests, limit 2 CPUs. |

The capacity measurements (tasks section 4) measure what slices 1 to 3 ship.

Not approved. Each needs its own change and its own approval before code is written:

| Decision | Recommendation |
| --- | --- |
| Slice 4, direct path | Opt-in per installation, after a security review of public media ports. |
| Slice 5, media pool | Start only when the send-path measurement shows core-elx is the limit. |
| A dedicated UDP address for an installation we run | The chart offers the option (task 3.7). Using it on a cluster is a separate decision, because it takes a public address. |
| SaaS relay | Cloudflare TURN per instance to start; own relay pods where traffic cost exceeds them. A relay shared by instances needs a separate design. |
