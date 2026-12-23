# Tasks

Slices 1 to 3 must land in this order. Several replicas before slice 1 break relayed
video.

## 0. Before starting
- [ ] 0.1 Archive `add-webrtc-turn-relay` before this change is archived, because this change
      modifies its `webrtc-ice-relay` spec. Building slices 1 to 3 does not wait for it
- [x] 0.2 Owner decisions in design.md, "Decisions by the owner"
- [x] 0.3 Sender pacing (#7660); it is required for media through the shared gateway

## 1. Single hop
- [x] 1.1 Pass `ice_port_range` and `ice_ip_filter` from configuration through
      `WebRTCViewerBin` to the Membrane WebRTC sink
- [x] 1.2 Refuse a viewer with a capacity error when the range is full; count refusals
- [x] 1.3 Stop minting peer credentials for the chart-managed server; keep them for
      external relays
- [x] 1.4 Chart: media port range on core-elx, `mediaPeerCIDRs` for the TURN server,
      always-rendered TURN NetworkPolicy (and the Calico variant), egress check at
      TURN start; render failures for missing values
- [x] 1.5 Remove the TURN pods from every chart-wide egress allow policy
- [x] 1.6 Tests: helm unittest for the policies and failures; an integration test in
      which a relay-only client connects and core-elx holds no allocation
- [ ] 1.7 Prove on a dev cluster that a credentialed client cannot reach a pod or a
      port outside the media range

## 2. The relay
- [ ] 2.1 Go service on `pion/turn` v5: N `SO_REUSEPORT` UDP listeners, TCP and TLS
      listeners, REST credentials, bounded relay port range, configured buffers
- [ ] 2.2 Destination check in the relay socket: current media pod addresses and the
      media port range; refresh from a headless Service; keep last known set for a
      bounded time
- [ ] 2.3 Per-credential allocation quota; TCP relaying (RFC 6062) not offered
- [ ] 2.4 Status endpoint on a cluster-only port: drops per socket class, packets,
      bytes, allocations, ports in use, granted buffer sizes, throttling, draining
- [ ] 2.5 core collects status and publishes `metrics.timeseries.webrtc.relay.*` to
      JetStream; alert rules for drop share, ports in use and unknown health
- [ ] 2.6 Image with non-root user, no capabilities, SBOM and signature like other
      service images; fuzz the parser entry points in CI
- [ ] 2.7 Move the benchmark into the repository with synthetic load only; run it
      for this image and publish the table in the docs
- [ ] 2.8 Chart and Compose switch to the image; remove the old image and its
      init-time configuration
- [ ] 2.9 Browser matrix: UDP, TCP and TLS relay in the supported browsers

## 3. Replicas
- [ ] 3.1 `replicas: 3`, topology spread, PodDisruptionBudget, RollingUpdate with
      `maxUnavailable: 0` and `maxSurge: 1`; render failure for several replicas with
      single hop off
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
- [ ] 3.7 Dedicated UDP LoadBalancer Service next to the shared gateway for TCP and TLS;
      document when to use which
- [ ] 3.8 Watch the gateway's UDP receive-buffer errors and alert on them; measure the
      shared gateway with paced senders and a raised `net.core.rmem_default`

## 4. Direct path (needs approval)
- [ ] 4.1 Public address advertisement (`host_to_srflx_ip_mapper`) through an upgraded
      or patched `membrane_webrtc_plugin`
- [ ] 4.2 Chart and Compose options to publish the media port range; off by default
- [ ] 4.3 Metric for the share of direct, relayed and websocket viewers
- [ ] 4.4 Security review of a public media port range

## 5. Media pool (needs approval)
- [ ] 5.1 Agree the subscriber contract with `add-scalable-camera-recording-plane`
- [ ] 5.2 Media role without migrations, Oban queues or EventWriter
- [ ] 5.3 Cross-pod subscription stream with bounded queues and its own keyframe cache
- [ ] 5.4 Placement by free capacity; refusal when all pods are full
- [ ] 5.5 Owner loss: one new owner, one uplink, viewers resume

## 6. Capacity
- [ ] 6.1 Measure the media server per core with real camera streams
- [ ] 6.2 Measure across nodes and over a real network path
- [ ] 6.3 Publish the sizing page; mark estimates
