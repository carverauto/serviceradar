# Change: Scale the WebRTC media relay and media path

## Why
Relayed camera video loses packets while the TURN server's CPU is mostly idle.
The cause is in how media crosses the server, not in the size of the machine:

- Every media packet crosses the TURN server twice, because the browser and
  core-elx each hold an allocation on it. The second allocation's traffic enters
  through the client port, UDP 3478.
- The TURN server reads that port with one socket, one 1 MiB receive buffer and
  one process. Two camera keyframes that arrive together fill the buffer, and the
  kernel drops the rest.
- The server can only run as one replica. Two allocations on two replicas cannot
  reach each other, because each replica admits only its own pod address.

Sender pacing makes the bursts smaller. It does not remove the single reader, the
second crossing or the one-replica limit. The media path must grow by adding pods
and must survive the loss of one.

## What Changes
In this order. Each slice ships and is useful alone.

1. **Single hop.** core-elx binds media sockets in a bounded UDP port range and
   sends straight to the browser's relay address. It no longer allocates on our
   TURN server. This removes the shared receive path for media and is the
   precondition for more than one replica.
2. **A relay we control.** Replace the stock TURN image with a small Go server
   built on the `pion/turn` library: several `SO_REUSEPORT` listeners, sized
   buffers, an exact check of destination address *and port*, drain, and loss
   counters. Relay drops and load go through JetStream and raise alerts.
3. **Three replicas by default**, spread over nodes, with a PodDisruptionBudget,
   `maxUnavailable: 0`, drain and automatic ICE restart. Works behind the shared
   gateway's UDP 3478 listener. Docker Compose runs one.
4. **Direct path (opt-in).** Media pods with a public address serve browsers
   without the relay. The relay stays as the fallback for restrictive networks.
5. **Media pool.** Camera pipelines and viewers can run apart from the control
   plane, and one camera can serve viewers on several media pods from one uplink.
6. **Capacity model.** The benchmark behind these choices moves into the
   repository and is run again whenever the relay changes.

Sender pacing is still needed. In the benchmark a default Envoy UDP proxy, as the shared
gateway uses it, lost 12% of an unpaced stream with one viewer. Pacing reduces this but
does not end it, so the design also offers a dedicated UDP load balancer for media.

## Impact
- Affected specs: `webrtc-ice-relay` (created by `add-webrtc-turn-relay`, which
  must be archived before this change is), `camera-streaming`, new `webrtc-media-plane`
- Related changes: `add-scalable-camera-recording-plane` owns the one-source,
  one-uplink rule. Slice 5 builds on it and must not add a second fan-out design.
- Affected code: `elixir/serviceradar_core_elx/lib/serviceradar_core_elx/camera_relay/`,
  the ICE credential provider in `serviceradar_core`, the web-ng camera player,
  the chart's TURN templates and values, `docker-compose.yml`, a new Go service,
  `docs/docs/webrtc-turn-relay.md`
- **Behavior change for operators:** the TURN server goes from one pod to three,
  and its egress is limited by a NetworkPolicy even when chart-wide network policy
  is off
- Not affected: Cloudflare TURN stays a supported choice with no relay pods
