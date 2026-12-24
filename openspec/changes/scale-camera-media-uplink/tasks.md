# Tasks

Phase 0 decides whether the rest is built. Each later phase ships alone and in order.

## 0. Measure (stop gate)
- [ ] 0.1 Owner decisions 1, 2, 4, 5 and 6 in design.md, section 10
- [ ] 0.2 `fix/gateway-long-streams` merged
- [ ] 0.3 Load generator: synthetic H.264, RTSP server mode and media client mode,
      per-frame identity, loss and delay report; proof of its own capacity
- [ ] 0.4 Prototype `StreamMedia` in proto, agent and gateway behind a build-time switch
      that no release enables
- [ ] 0.5 Start the bench's gateway and core nodes with a scheduler count equal to the test
      pod's CPU limit, not the shipped `+S 2:2` and `+S 4:4`, and record it
- [ ] 0.6 Run G1 to G6 and the comparison run; try 32, 64 and 96 streams per connection
- [ ] 0.7 Write the results into qualification.md with hardware and versions. Decide
      pass, middle or stop with the owner. **Nothing below starts before this**

## 1. One stream per camera
- [ ] 1.1 Final messages in `proto/camera_media.proto`; generated Go and Elixir code
- [ ] 1.2 Gateway handler: identity at open, one owner process per stream, bounded read,
      forward and wait, acknowledgement each second with lease, expiry and revocation check
- [ ] 1.3 Refuse at the gateway before core is asked to open a relay
- [ ] 1.4 Gateway-to-core hop as decided in 0.7
- [ ] 1.5 Agent: `StreamMedia` when the gateway announces it, otherwise `UploadMedia`;
      transport setting "automatic" or "batched"
- [ ] 1.6 Agent numbers every frame, including those discarded after packet loss from
      the camera
- [ ] 1.7 Owner decision 9; gateway and core-elx releases choose their scheduler count as
      decided there (recommended: the container's CPU limit clamped to today's value as
      floor and a fixed upper bound)
- [ ] 1.8 Tests over a real listener: stream beyond 16 MB, slow core, wrong agent, revoked
      certificate, core restart, both directions of version skew

## 2. Connections and loss
- [ ] 2.1 Media connection pool in the agent, separate from control; spread reopening
- [ ] 2.2 The gateway forwards the lease token and core compares it with the relay's stored
      token in constant time; in the same change or a later one, core accepts media
      through a gateway other than the control gateway and stores it; the gateway
      announces the capability only with such a core
- [ ] 2.3 Per-camera queues, shared budget, keyframe-aligned drop, `dropped` message
- [ ] 2.4 Recorded streams before viewer-only streams; core tells the agent which are recorded
- [ ] 2.5 The recorder stores the reason and exact limits of a reported gap
- [ ] 2.6 Gateway drain moves streams without ending control

## 3. Admission and settings
- [ ] 3.1 Bandwidth, CPU and memory counters on agent, gateway and core replica;
      published as metrics through JetStream
- [ ] 3.2 Admission on all three; defaults and safety ceiling from the ladder
- [ ] 3.3 Settings resource, Settings page, admin API, change history and settings backup;
      delivery to agents and gateways; last known values after a restart of core
- [ ] 3.4 Refusal reasons on the camera page, in the API and in the waiting list; one event
      for a camera that stays refused
- [ ] 3.5 Remove the two environment variables
- [ ] 3.6 Core replica chosen by free bandwidth; relay leases renewed per node in one statement
- [ ] 3.7 Ladder steps 1 to 4 with faults; publish densities and hardware in the docs

## 4. Hand-over to the recording plane
- [ ] 4.1 Give the findings in design.md, section 6, to
      `add-scalable-camera-recording-plane` as tasks there
- [ ] 4.2 Agree `StreamMedia` as the recorder's ingest contract for its tasks 1.7 and 2.3
- [ ] 4.3 Sizing page for operators: formula, table, when to record locally; targets and
      measurements marked as such

## 5. Agent groups
- [ ] 5.1 Owner decisions 7 and 8. Agree the self-stop rule with task 1.3 of the recording plane
- [ ] 5.2 Camera agent group: resource, page, API; check that all agents of a group have the
      discovery assignment
- [ ] 5.3 Assignment by free bandwidth; planned move; "Spread cameras again" with a preview
- [ ] 5.4 Agent stops a camera after 30 s without acknowledgement; core and recorder refuse
      older epochs
- [ ] 5.5 Automatic move after a lost agent, only once task 1.3 there is qualified
- [ ] 5.6 Fault run "agent of a group killed"

## 6. Clean up
- [ ] 6.1 Two releases later: remove `UploadMedia`, the camera heartbeat and close calls and
      `CameraMediaSessionTracker`
