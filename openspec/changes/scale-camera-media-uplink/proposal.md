# Change: Scale the camera media uplink

## Why

An agent can carry 16 camera streams and a gateway 32. Both numbers are fixed
guesses, not measurements, and they apply to recording as much as to viewing,
because continuous recording opens the same relay. An invented estate of 10,000
recorded cameras would need 625 agents and 313 gateways. That is not usable.

Raising the two numbers is not enough. Today every group of frames is a new
request, the gateway reads a whole request before it forwards any of it, and every
frame passes through one shared process. All camera media of an agent shares one
TCP connection with its control stream. All relays of a gateway go to one core
replica.

## What Changes

In this order. Measurement comes first and can stop the work.

1. **Measure.** A synthetic load generator and the simplest prototype of the new
   transport. If it misses the numbers in [qualification](qualification.md), the
   work stops there and the owner chooses again.
2. **One stream per camera.** A new RPC, `StreamMedia`, stays open for as long as the
   camera is relayed. It carries open, frames, acknowledgements, lease and close.
   Identity is checked when it opens. A slow receiver slows the sender.
3. **Separate media connections.** The agent opens a small pool of connections for
   media, apart from its control connection. The HTTP/2 limit of 100 streams per
   connection then limits a connection, not the number of cameras.
4. **No process that all cameras share.** The gateway keeps each session in its own
   stream process, as core already does.
5. **Admission by capacity.** Fixed session counts are replaced by budgets for
   bandwidth, CPU and memory. A refusal names what is full. Settings are product
   settings with working defaults, not Helm values.
6. **Honest loss.** When a link is too slow, viewer-only streams give way before
   recorded ones, and every frame dropped from a recorded stream becomes a
   recorded gap.
7. **Distribution.** Relays spread over core replicas and gateways. Cameras of one
   site spread over a group of agents and move when an agent is lost.

Targets to prove, not measurements: 1,000 cameras on one gateway; at least 250 and
if possible 500 on one agent, at 4 Mb/s each.

A site that records everything should still record near its cameras. At the invented
estate above, video is 40 Gb/s. [Design, section 6](design.md#6-where-recording-happens)
shows the sums.

## Why a separate change

`add-scalable-camera-recording-plane` decides where a camera is recorded, who owns it
and how it moves between recorders. It already says that gateway media capacity
"must scale too", but does not say how. This change is that transport. It is useful
without recorder pools, because viewers need it as well, and it can be measured,
shipped and rolled back alone. It adds requirements and modifies none, so the two
changes can be archived in either order.

| Subject | Owner |
| --- | --- |
| Agent to gateway to core or recorder: streams, connections, admission, loss on the way | this change |
| Agent groups and moving a camera between agents | this change; the proof that the old agent has stopped is agreed with task 1.3 of the recording plane |
| Recorder pools, recorder assignment, fencing, storage modes, recorder limits | `add-scalable-camera-recording-plane` |
| Which cameras are recorded, and the list of cameras that wait | `add-camera-recording-rules` |
| Recording while disconnected, and upload to S3 later | `add-edge-recording-archive` |
| Disk spool of core-attached capture | `add-persistent-camera-spool` |
| Core to browser: relay servers, ICE, viewers | `scale-webrtc-media-relay` |

Order: phases 0 to 3 here come before the 1,000-stream step of the recording plane's
ladder (its task 5.2) and before cloud ingest to assigned recorders (its task 2.3).
Phase 5 here waits for its task 1.3.

## Impact

- Affected spec: `camera-streaming` (ADDED requirements only)
- Affected code: `proto/camera_media.proto`, `go/pkg/agent` camera relay,
  `go/pkg/agentgateway`, `elixir/serviceradar_agent_gateway` camera media modules,
  core-elx camera ingress, camera settings in core and web-ng, a new load generator
- Depends on the branch `fix/gateway-long-streams`, which stops the gateway from
  ending a stream after 16 MB in total
- Old agents and old gateways keep working. `UploadMedia` stays for two releases
- **Behavior change for operators:** the environment variables
  `CAMERA_RELAY_MAX_SESSIONS_PER_AGENT` and `CAMERA_RELAY_MAX_SESSIONS_PER_GATEWAY`
  stop having an effect and are removed. The chart never offered them
- Not affected: how browsers receive video
