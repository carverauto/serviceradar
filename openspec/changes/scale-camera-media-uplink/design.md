# Design: scale the camera media uplink

All estates and loads here are invented. A density marked "target" has not been
measured. [Qualification](qualification.md) says how each is proved.

## 1. What limits us today

Read in the source, not measured.

| Limit | Where | Effect |
| --- | --- | --- |
| 16 sessions per agent, 32 per gateway | `serviceradar_agent_gateway/config/runtime.exs`, `camera_media_session_tracker.ex` | Hard limit, also for recording. The chart and Compose do not set it |
| The gateway checks the limit after core has opened the relay | `camera_media_server.ex`, `open_relay_session/2` | A refusal costs a full open and close in core |
| The gateway collects a whole upload before it forwards it | `upload_media/2` uses `Enum.map`; `CameraMediaForwarder` uses `Enum.to_list` | A long-lived `UploadMedia` stream would never deliver a frame |
| Every frame is a call to one gateway process | `CameraMediaSessionTracker.record_chunk` | One slow moment delays all cameras |
| A new request for every upload, with a certificate check and a helper process | `upload_media/2`, `GatewayClient.UploadMedia` | Cost grows with frames, not with cameras |
| 100 HTTP/2 streams per connection | `application.ex`, `edge_grpc_adapter_opts/1` | Limits uploads in flight today; would limit cameras with one stream each |
| Media, control, config and status share one agent connection | `gateway_client.go` | A lost packet or a full window delays all of them. Edge records already have their own connection |
| Every relay goes to the first core node in the list | `CoreNodeForwarder.select_core_node/1` | One core replica carries all cameras of a gateway |
| Gateway to core is one Erlang distribution link, with TLS, shared with cluster traffic | `CameraMediaForwarder` | Unknown ceiling; a full link can delay cluster messages |
| The media gateway must be the control gateway | `RelaySessionLifecycle.ensure_assignment/2` compares `gateway_id` | A second connection that lands on another gateway is refused |
| Core never checks the lease token | `CameraMediaServer` only checks it is not empty; `CameraMediaIngress.request_attrs/1` drops it; `ensure_assignment/2` does not compare it | Today a media request is checked for the mTLS-bound agent ID, the relay session, the camera and profile and the `gateway_id`, but never for the per-relay lease token issued in the open command. That token must be checked before the `gateway_id` match is dropped |
| Fixed scheduler counts: gateway `+S 2:2`, `+SDcpu 2`, `+SDio 2`; core-elx `+S 4:4`, `+SDcpu 4`, `+SDio 4` | `rel/vm.args.eex` of each release; `rel/env.sh.eex` keeps them there on purpose so `ELIXIR_ERL_OPTIONS` cannot override them | A shipped gateway stops at about 2 CPUs whatever its pod limit, a core-elx node at about 4. The caps keep the scheduler count near the pod's CPU limit to avoid CFS throttling; the gateway floors a 1-core limit at 2 on purpose |

Core itself has no shared process per frame: each relay has its own process and its
pipeline is found in a table. Core also has no admission limit at all.

## 2. Transport

### Decision: one bidirectional stream per camera, over a few media connections

```
agent
  control connection ---- control stream, config, status --------> gateway A
  media connection 1 ---- StreamMedia x up to 64 cameras --------> gateway A
  media connection 2 ---- StreamMedia x up to 64 cameras --------> gateway B
```

`rpc StreamMedia(stream MediaClientMessage) returns (stream MediaServerMessage)`

| Direction | Messages |
| --- | --- |
| Agent to gateway | `open` (first message, same fields as today's open request), `chunk`, `dropped`, `close` |
| Gateway to agent | `opened`, `ack` (last sequence accepted, lease expiry, drain flag), `refused` (reason), `close` |

- **Open is the first message**, not a separate call. A load balancer can send every
  connection to a different gateway. A stream that carries its own open works on any
  of them, and no session has to be looked up on another gateway.
- **Acknowledgements** go out once a second. They mean "accepted by core or the
  recorder", never "stored". The recording catalog alone says what is stored. The
  acknowledgement also renews the lease, so the separate heartbeat request goes away.
- **Backpressure is HTTP/2 flow control.** The gateway reads one message, hands it on,
  waits for the reply and then reads the next. When core is slow the stream window
  (1 MiB) fills and the agent's send blocks. No credit scheme of our own.
- **Identity once.** The client certificate is checked at open and the agent ID is
  bound to the stream. Chunks do not repeat it. A stream can outlive a certificate, so
  each acknowledgement also checks expiry and the local revocation list, which is a
  table read. A revoked or expired agent loses its streams within two seconds.
- The per-message limit stays 1 MiB of payload. The stream has no total limit.

`StreamDesktopMedia` already uses this shape in the same gateway.

### Alternatives

| Option | For | Against |
| --- | --- | --- |
| **One stream per camera (chosen)** | A slow camera blocks only itself. gRPC does flow control and fairness. Simple to reason about and to stop | One process per camera in the gateway |
| Many cameras in one stream | Fewer streams | We would write our own flow control and fairness. One slow camera stalls the others |
| Keep `UploadMedia`, raise the limits | No protocol change | Cost per frame stays. No useful backpressure |
| One connection per camera | No head-of-line blocking at all | Hundreds of TLS sessions per agent, and slower recovery after a gateway restart |
| QUIC or another protocol | No head-of-line blocking between cameras | New stack on both sides. Reconsider only if measurement shows a need |

### Media connections

Streams of one connection share a TCP connection, so a lost packet delays them all
for about one round trip. One connection is also one Erlang connection process on the
gateway, which can use about one CPU core. A pool bounds both effects.

- One connection per 64 streams, at most 16, opened when needed. 250 cameras use 4
  connections and 500 use 8.
- The server limit of 100 streams per connection stays as a guard. The agent counts
  streams itself, because the Go client waits without an error when the server limit
  is reached.
- Media never uses the control connection. Loss of a media connection does not touch
  control, and only its own cameras reopen. Reopening is spread over 5 seconds.
- 64 and 16 are starting values. Phase 0 measures 32, 64 and 96.

### Gateway to core or recorder

Start with what exists: the stream process calls the relay's ingress process in core
over Erlang distribution, one call per frame, and waits. That gives order and
backpressure with no new code.

It has a likely ceiling, so phase 0 measures it alone. If one node pair cannot carry
1 Gb/s, or cluster messages become slow while it does, the gateway sends media over
the same `StreamMedia` RPC on its own mTLS connections to core. That is one protocol
on both hops.

For central recording the gateway should send to the assigned recorder and not
through core. That routing belongs to the recording plane (its task 2.3). This change
provides the RPC a recorder can accept, and keeps the target a property of the
session so that the two fit.

## 3. When a link is too slow

The agent keeps a queue per camera, bounded in bytes, within one budget for all
cameras of 1 GiB by default. When every camera backs up at once, that budget lasts about
8 s for 250 cameras and 4 s for 500, at 4 Mb/s.

| Stream | Queue | When the queue is full |
| --- | --- | --- |
| Viewers only | 2 MiB, about 4 s at 4 Mb/s | Drop up to the next keyframe, then continue |
| Recorded, with or without viewers | 8 MiB, about 16 s at 4 Mb/s | Drop up to the next keyframe, then continue, and report the gap |

- **Recorded streams come first.** When a recorded stream's queue is half full, or the
  shared budget is, the agent stops viewer-only streams, newest first, with the reason
  `agent_uplink`. They may open again after a minute without pressure.
- **Loss is never silent.** The agent numbers every frame before it can be dropped. The
  recorder already turns a jump in the numbers into a recorded gap. `dropped` adds the
  reason and the number of frames.
- One hole exists today: after packet loss from the camera, the agent discards frames
  until the next keyframe *before* it numbers them, so the recorder sees no jump. The
  agent must number those too.
- When a stream breaks, frames sent after the last acknowledgement may be lost. They are
  not sent again; the recorder shows them as part of the gap.
- A memory queue covers seconds. It does not survive an agent restart or a long
  outage. A site that must not lose video during an outage records locally. This
  change adds no disk buffer to the agent.
- A camera on TCP is slowed when its queue is full and may drop frames itself. The
  agent therefore keeps reading and drops in its own queue, where it can count.

## 4. Admission

### Decision: budgets, checked before core is asked

A stream is admitted when all of these hold on the agent, the gateway and the core
replica or recorder that would carry it:

- reserved bandwidth plus this stream is within the bandwidth budget
- CPU use over the last minute is below 70%
- memory is below 80% of the limit, counting 1 MiB per stream for its window

The reservation is the stream's measured bitrate over the last minute times 1.25. For a
new stream it is the bitrate in its profile (`ServiceRadar.Camera.StreamFigures`), or
6 Mb/s when that is unknown. Limits apply to new streams only. A running stream is
never ended by admission, apart from the viewer-only streams in section 3.

The default bandwidth budget is a figure per CPU core set by the highest passed step of
the qualification ladder, times the CPUs the process may use: the effective scheduler
count for the gateway and core-elx (section 10, decision 9) and the process CPU limit
(`GOMAXPROCS`) for the Go agent, never the cores of the host. Until then no default is
claimed. One safety ceiling on count
remains, at the highest level that passed qualification.

Each participant decides from its own counters. Agents report theirs on the control
stream and gateways to core. There is no central reservation for bandwidth.

### Refusals

One closed list: `agent_bandwidth`, `agent_cpu`, `agent_memory`, `agent_uplink`,
`gateway_bandwidth`, `gateway_cpu`, `gateway_memory`, `core_capacity`,
`core_unavailable`, `recorder_capacity`, `safety_ceiling`. The camera page and the API
show it in plain words with the current use and the budget. The list of waiting
cameras in `add-camera-recording-rules` shows the same reason. A camera that keeps
being refused makes one event, not one per attempt.

When a gateway refuses for capacity, the agent tries another connection, at most three
times, because a load balancer may reach a gateway with room.

### Settings

| Setting | Scope | Default |
| --- | --- | --- |
| Media bandwidth budget | agent, partition, installation; gateways | automatic, from CPU |
| CPU and memory thresholds | installation | 70%, 80% |
| Agent queue budget | agent, partition, installation | 1 GiB |
| Safety ceiling, cameras | agents; gateways | highest qualified level |
| Transport | agent, installation | automatic |

They follow `ServiceRadar.Edge.PipelineSettings`: rows in CNPG, resolved as agent, then
partition, then installation, then code default, edited in Settings and the admin API.
Agents get them with their config. Gateways have no database, so core sends them when
a gateway joins and on change, and a gateway keeps the last values it received. No
Helm value exists for any of them.

## 5. Shared work

**Gateway.** The stream's own process holds the session. A registry prevents two streams
for one relay. Bandwidth and stream counts are atomic counters. Nothing is called per
frame except the relay's own ingress process. `CameraMediaSessionTracker` remains for
`UploadMedia` and goes away with it.

**Database.** Today each relay renews its lease every 5 seconds, and each continuous
recorder renews its claim every 5 seconds. For 10,000 recorded cameras that is about
4,000 transactions a second that record nothing new. Core renews the relays of one
node in one statement every 10 seconds instead; the 30-second lease stays. The
recorder claim belongs to the recording plane, which should do the same.

**Core replicas.** The gateway picks the core replica with the most free bandwidth
among those that accept relays, instead of the first in the list. Core checks its own
admission in the open call. Viewers and recorders already find a relay's node through
`RelayHosts`.

**Gateways.** Connections are spread by the load balancer. That is enough because each
agent has several and a stream works on any gateway. Core must stop requiring that the
media gateway is the control gateway. The agent identity, the lease token and the
camera and profile still have to match, and the media gateway is stored for display.
Core does not check the lease token today (section 1), so the gateway must forward it
and core must compare it with the relay's stored token, in constant time, before or in
the same change that drops the `gateway_id` match, never after.
Adding a gateway moves no running stream. A gateway that drains asks its agents to
reopen elsewhere.

## 6. Where recording happens

Invented estate: 10,000 cameras, 4 Mb/s each, all recorded. 4 Mb/s is an assumption.

```
video                10,000 x 4 Mb/s            = 40 Gb/s = 5 GB/s
per day              5 GB/s x 86,400 s          = 432 TB
30 days              432 TB x 30                = 12.96 PB, before replication
```

Every hop carries it in and out again:

| Path | Through gateways | Through core | WAN or backbone |
| --- | --- | --- | --- |
| Central, through core (today) | 40 in, 40 out | 40 in, 40 out | 40 Gb/s |
| Central, gateway to recorder | 40 in, 40 out | viewed cameras only | 40 Gb/s |
| Recorder near the cameras | viewed cameras only | viewed cameras only | viewed cameras only |

With 5% of cameras watched at once, the last row is 500 streams, or 2 Gb/s.

**Decision: record near the cameras for a site of more than about 200 recorded cameras**
(800 Mb/s), or wherever the uplink is not clearly larger than the video. Central
recording remains right for small sites and for cameras in the same data centre. The
200 is a recommendation from the sums, not a limit in the product.

The agent sends `StreamMedia` to a recorder in its own network in the same way as to a
gateway, so a site does not need a second transport. Placement, the local recorder and
its storage belong to the recording plane.

### Density

Number of machines for 10,000 cameras. **All densities except the first row are targets
to prove.** "With room" fills each machine to 80%, so that others can take over.

| Case | Agents | Gateways | Recorders |
| --- | --- | --- | --- |
| Today's limits: 16 per agent, 32 per gateway, 16 per recorder | 625 | 313 | 625 |
| Agent 100, gateway 500, recorder 100, all video central | 100 (125 with room) | 20 (25) | 100 (125) |
| **Minimum target:** agent 250, gateway 1,000, recorder 250, all central | 40 (50) | 10 (13) | 40 (50) |
| **Full target:** agent 500, gateway 1,000, recorder 500, all central | 20 (25) | 10 (13) | 20 (25) |
| Minimum target, recorded near the cameras, 5% watched | 40 (50) | 3 for availability, 1 for load | 40 (50) |
| Full target, recorded near the cameras, 5% watched | 20 (25) | 3 for availability, 1 for load | 20 (25) |

For any estate: `machines = ceil(cameras / (density x 0.8))`, per site, not per estate.
Many small sites need at least one agent each.

What a target density means for one machine at 4 Mb/s:

| Machine | Cameras | Network |
| --- | --- | --- |
| Agent | 250 | 1 Gb/s in and 1 Gb/s out: needs more than a 1 GbE port |
| Agent | 500 | 2 Gb/s in and 2 Gb/s out: needs 10 GbE |
| Gateway | 1,000 | 4 Gb/s in and 4 Gb/s out, both encrypted |
| Recorder | 250 | 1 Gb/s in, 125 MB/s of sustained writes, 10.8 TB a day |
| Recorder | 500 | 2 Gb/s in, 250 MB/s of sustained writes, 21.6 TB a day |

Agent densities are for the native RTSP reader. A camera whose media passes through a
Wasm plugin costs a plugin instance and is measured separately.

### Findings to hand to the recording plane

These would hold recorders below the target densities and are not solved here:

- 16 sessions is a hard maximum in `ServiceRadarNVR.Config`; the default is 1.
- The ingest listener takes one request per connection, on 2 acceptors with 8
  connections each, so 16 at once.
- The recorder's Erlang VM runs with 2 schedulers.
- `SERVICERADAR_NVR_MAX_SPOOL_BYTES` allows at most 1 TiB: 2.4 hours of 250 cameras.
- 262,144 blocks per volume at about 10 MiB is at most 2.7 TB: 6.1 hours of 250 cameras.
  Local-only retention is not possible at that density with this layout.
- A 10 MiB block at 4 Mb/s closes every 21 seconds. 10,000 cameras close 477 blocks a
  second, each with its own database writes.
- Every core replica starts a recorder for every policy, and those without the relay
  give up. That work grows with cameras times replicas.

## 7. Cameras of one site over several agents

**Decision: an operator puts agents that can reach the same cameras into a camera agent
group.** Without a group everything stays as it is: the camera belongs to the agent
that found it.

- Core gives a camera without an agent to the group's agent with the most free
  bandwidth. It stays there. Nothing is balanced automatically, because each move
  interrupts video. "Spread cameras again" is a button with a preview.
- An agent resolves a camera's address through the plugin assignment that discovered
  it. Every agent of a group therefore needs that assignment, though only one runs the
  discovery. The page names agents that lack it.
- If `ServiceRadar.Edge.TargetPlacement` from `distribute-snmp-targets-across-agents`
  exists by then, camera groups implement it. If not, the rule above is small enough
  to stand alone.

**When an agent is lost.** Two agents must not both own a camera, and a missed heartbeat
does not prove that the old one stopped. So the agent stops itself:

1. An agent that has had no acknowledgement for a stream for 30 seconds, by its own
   monotonic clock, closes the camera connection.
2. Core waits 60 seconds after the last lease renewal it stored, then assigns the camera to
   another agent of the group with a higher epoch. The renewal can be 10 seconds older than
   the last acknowledgement, which leaves 20 seconds of margin.
3. Core and recorders refuse media with an older epoch.

Expected gap: up to about 90 seconds, recorded as a gap. A planned move, or an agent that
drains, closes first and then opens elsewhere, so its gap is a few seconds.

The recording plane forbids takeover on elapsed time until its task 1.3 has qualified
such a rule. Automatic moves therefore wait for that task. A camera that records
locally under an offline grant keeps running without the platform and is never moved
automatically. Until then a person moves cameras of a lost agent.

## 8. Compatibility

| Agent | Gateway | Result |
| --- | --- | --- |
| Old | New | `UploadMedia` as today, with the new admission |
| New | Old | The gateway does not announce `StreamMedia`; the agent uses `UploadMedia` on its control connection, with the old limit of 16 cameras |
| New | New | `StreamMedia` |
| Any | New, with old core | Works. The gateway sends core the same ingress messages as today. The media gateway check and core admission are missing, so media stays on the control gateway |

- Order: core, then gateways, then agents. Each step works alone.
- Gateways announce `camera_stream_media` only when core supports the changed gateway
  check. An agent opens separate media connections only then. If a gateway was rolled back
  since, the call returns `UNIMPLEMENTED` and the agent falls back.
- Rollback: set Transport to "batched", which acts at the next open and needs no
  deployment. Rolling back a gateway or an agent works through the table above.
  Database changes only add columns.
- `UploadMedia` and the old tracker go two releases after agents that use `StreamMedia`
  have shipped.

## 9. Risks

- **The Elixir gateway cannot carry 4 Gb/s each way.** This is the largest risk. Phase 0
  finds out before anything is built on it. Fallbacks, each needing approval: accept
  a lower density and run more gateways, or move only the media listener to a small Go
  service with the same RPC and admission.
- **One gateway loses 1,000 cameras at once.** Agents reopen over 5 seconds on other
  gateways, which need the free 20%. A soak test covers it.
- **A long stream hides a leak.** The 24-hour soak watches memory per stream.
- **Budgets refuse too early.** The refusal shows use and budget, and the operator can
  raise the budget.

## 10. Decisions for the owner

| # | Question | Recommendation |
| --- | --- | --- |
| 1 | One stream per camera over a small pool of media connections? | Yes |
| 2 | Stop after phase 0 if the prototype misses its numbers? | Yes. In the middle range, accept more gateways rather than a rewrite |
| 3 | Is a Go media listener allowed as the fallback? | Decide only if phase 0 fails |
| 4 | Drop viewer-only streams before recorded ones? | Yes |
| 5 | Replace the two session limits with budgets and one ceiling? | Yes |
| 6 | Recommend local recording above about 200 recorded cameras per site? | Yes, as advice in the product, not as a rule |
| 7 | Agent groups set by hand, no automatic balancing? | Yes |
| 8 | Move cameras automatically, with a gap of up to about 90 seconds, when an agent is lost? | Yes, after task 1.3 of the recording plane |
| 9 | How does a gateway or core-elx release choose its scheduler count? | Open. Recommended, not decided: at start, derive it from the container's CPU limit, clamped to today's value as the floor (2 for the gateway, 4 for core-elx) and a fixed upper bound. Between floor and bound a node never runs more schedulers than its CPU quota; a pod below the floor keeps today's floor, as it does now. Alternative: a chart value per release. Needed before a gateway carries 1,000 streams |

## 11. Open questions

Rare cases, not planned work:

- **An agent pauses for more than 60 seconds and resumes** (a suspended VM). It may read a
  camera for a moment beside the new agent. The old epoch is refused, so recordings stay
  correct; a camera that allows one connection may refuse one of them briefly.
  Likelihood low, cost of a fix high. Recommended: accept.
- **Blocked streams use up a connection's shared window** (4 MiB for up to 64 streams) and
  slow healthy ones. Likelihood unknown. Phase 0 tests it; the fix is a larger
  window, which costs memory.
- **Many cameras send keyframes at the same moment** after a reconnect. Likely after a
  gateway restart, and short. The spread over 5 seconds should be enough. The soak
  measures it.
- **Revocation is known only to the gateway that received it.** This is so today for every
  agent call. Long streams make it more visible. Not solved here.
