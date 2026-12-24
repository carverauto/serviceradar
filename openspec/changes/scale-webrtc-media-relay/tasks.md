# Tasks

Slices 1 to 3 must land in this order. Several replicas break relayed video while media
can still cross the relay twice; slice 2 removes that mode, so slice 3 follows it.

## 0. Before starting
- [ ] 0.1 Archive `add-webrtc-turn-relay` before this change is archived, because this change
      modifies its `webrtc-ice-relay` spec. Building slices 1 to 3 does not wait for it
- [x] 0.2 Owner decisions in design.md, "Decisions by the owner"
- [x] 0.3 Sender pacing (#7660); it is required for media through the shared gateway

## 1. Single hop
- [x] 1.1 Pass `ice_port_range` and `ice_ip_filter` from configuration through
      `WebRTCViewerBin` to the Membrane WebRTC sink
- [x] 1.2 Refuse a viewer with a capacity error when the range is full; count refusals
- [x] 1.3 Opt-in value `webrtc.turnServer.singleHop`, default false. With it off nothing
      changes, including peer credentials and rendering. With it on, stop minting peer
      credentials for the chart-managed server; keep them for external relays
- [x] 1.4 Chart, only with `singleHop` on: media port range on core-elx, `mediaPeerCIDRs`
      for the TURN server, always-rendered TURN NetworkPolicy (and the Calico variant),
      egress check at TURN start; render failures for missing values
- [x] 1.5 Only with `singleHop` on: remove the TURN pods from every chart-wide egress
      allow policy
- [x] 1.6 Tests: helm unittest for the policies and failures with `singleHop` on and for
      unchanged rendering with it off; an integration test in which a relay-only client
      connects and core-elx holds no allocation
- [ ] 1.7 Prove on a dev cluster that a credentialed client cannot reach a pod or a
      port outside the media range

## 2. The relay
- [x] 2.1 Go service on `pion/turn` v5: N `SO_REUSEPORT` UDP listeners, TCP and TLS
      listeners, REST credentials, bounded relay port range, configured buffers
- [x] 2.2 Destination check in the relay socket: current media pod addresses and the
      media port range; refresh from a headless Service; keep last known set for a
      bounded time
- [x] 2.3 Per-credential allocation quota; TCP relaying (RFC 6062) not offered
- [x] 2.4 Status endpoint on a cluster-only port: drops per socket class, packets,
      bytes, allocations, ports in use, granted buffer sizes, throttling, draining
- [x] 2.5 core collects status and publishes `metrics.timeseries.webrtc.relay.*` to
      JetStream; alert rules for drop share, ports in use and unknown health
- [x] 2.6 Image with non-root user, no capabilities, SBOM and signature like other
      service images; fuzz the parser entry points in CI
- [ ] 2.7 Move the benchmark into the repository with synthetic load only; run it
      for this image and publish the table in the docs
- [ ] 2.8 Chart and Compose switch to the image, which refuses its own address as a
      relay destination; remove the old image and its init-time configuration, the
      double hop, the `singleHop` value and peer credentials for the chart-managed server
- [ ] 2.9 Browser matrix: UDP, TCP and TLS relay in the supported browsers
- [ ] 2.10 Remote desktop peers in core-elx bind inside the media port range and pair with
      the browser's relay address, like camera peers. Without this, remote desktop loses
      the chart-managed relay when 2.8 removes the double hop. Must land before 2.8

## 3. Replicas
- [ ] 3.1 `replicas: 3`, topology spread, PodDisruptionBudget, RollingUpdate with
      `maxUnavailable: 0` and `maxSurge: 1`
- [ ] 3.2 Drain in the relay: refuse new allocations, stay ready, report draining,
      exit when empty or at the drain deadline
- [ ] 3.3 ICE restart from core-elx (it is the offerer) with fresh credentials; same
      camera session and peer connection; staggered for a draining replica
- [ ] 3.4 Player: ask for an ICE restart on `disconnected` or `failed`; websocket
      playback only after the restart deadline
- [ ] 3.5 Tests on a cluster: rolling update, pod kill, gateway restart, forced
      source-port change, one-node cluster; record the picture gap for each, behind
      the gateway and behind a LoadBalancer Service
- [ ] 3.6 Compose: one relay on a network shared only with the media container
- [ ] 3.7 Dedicated UDP LoadBalancer Service next to the shared gateway for TCP and TLS,
      with `webrtc.turnServer.udpExternalHostname` (default `externalHostname`) for the
      UDP TURN URL; render failure for the split without it; document when to use which
- [ ] 3.8 Watch the gateway's UDP receive-buffer errors and alert on them; measure the
      shared gateway with paced senders and a raised `net.core.rmem_default`

## 4. Capacity
Measures what slices 1 to 3 ship; not a further slice.
- [ ] 4.1 Measure the media server per core with real camera streams
- [ ] 4.2 Measure across nodes and over a real network path
- [ ] 4.3 Publish the sizing page; mark estimates
