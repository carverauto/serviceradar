---
title: WebRTC TURN Relay
sidebar_label: WebRTC TURN Relay
---

# WebRTC TURN Relay

Live camera viewing can play over WebRTC. The WebRTC peer that sends the video
is not in the browser's network: it is an ExWebRTC peer inside the `core-elx`
process, which runs in the `serviceradar-core` pods. A browser outside the
cluster cannot reach a pod address, and the pod usually cannot reach the
browser either, because both sides sit behind NAT, firewalls and the chart's
NetworkPolicies. Without a relay, no ICE candidate pair succeeds.

On `/cameras`, each tile can start playing as soon as its relay is ready.
Browsers with H.264 WebCodecs support can show video from the status WebSocket
while WebRTC connects. A running relay can replay its latest cached keyframe
and subsequent frames. A new relay must connect to the camera and receive
its first keyframe.

The viewer switches to WebRTC when video starts playing. If setup fails or
the 8-second WebRTC media deadline expires, the viewer keeps playing over
the WebSocket. Browsers that need Media Source Extensions (MSE) for WebSocket
playback wait for the WebRTC attempt to fail before starting MSE. With WebRTC
disabled, the viewer uses WebSocket playback directly.

TURN lets WebRTC connect through the cluster boundary. The browser allocates a
relay address on the TURN relay, and core-elx sends the video to that address:

```mermaid
flowchart LR
  Browser([Browser viewer])

  subgraph Cluster["Kubernetes cluster"]
    GW["Gateway / LoadBalancer<br/>UDP+TCP 3478, TLS 5349"]
    TURN["serviceradar-turn<br/>relay ports: pod IP only"]
    Web["web-ng<br/>signaling + browser credentials"]
    Core["core-elx (serviceradar-core)<br/>ExWebRTC peer, media ports"]
    Secret[("Kubernetes Secret<br/>TURN shared secret")]
  end

  Browser -->|HTTPS signaling| Web
  Web <-->|ERTS RPC| Core
  Browser <-->|TURN client| GW --> TURN
  Core <-->|UDP, media port to relay port| TURN
  Secret -.->|mounted file| Web
  Secret -.->|mounted file| TURN
```

The working candidate pair is the browser's relay address and a core-elx pod
address. Host and server-reflexive pairs are still tried first, so a viewer on a
network that can reach the peer directly does not use the relay.

core-elx spreads the packets of a large video frame over up to 50 ms, so that a
high-resolution keyframe does not arrive at the browser's network as one burst.

## How the relay works

- core-elx binds one UDP port per camera viewer or remote desktop session inside
  `webrtc.media.portRange`. It allocates nothing on the relay and needs no
  credential for it.
- The relay sends to the current addresses of the core-elx pods, on the media
  ports, and to nothing else, its own address included. It finds the pods
  through the headless Service `serviceradar-webrtc-media` and follows them as they
  come and go. When DNS stops answering, it keeps the last known pods for a
  limited time and then refuses new viewers.
- A NetworkPolicy, `serviceradar-turn-media-egress`, sets the same limit in the
  network. It is rendered even when `networkPolicy.enabled` is false. The relay
  enforces its own check also where the network plugin ignores NetworkPolicy.
- A relay pod is ready once it has found the media pods. An update starts the new
  pod first and removes the old one when the new one is ready. Viewers on the old
  pod then fall back to the WebSocket, and new viewers use the new pod.
- A camera viewer that finds no free media port is refused with the error
  `webrtc_capacity` and plays over the WebSocket. The counter
  `serviceradar_camera_relay_viewer_refused_count` counts refusals by `reason`
  and `transport`.
- Remote desktop sessions use the same port range. The browser gets the TURN
  servers of `remoteAccess.desktop.rdp.webRTC.iceServers`; core-elx allocates on
  those servers too, except on the one at `webrtc.turnServer.externalHostname`,
  which it sends to directly. A session that finds no free port fails to open with
  the same errors, because remote desktop has no WebSocket playback. The counter
  has it under `transport="webrtc_desktop_media"`.

A TURN server outside the cluster cannot reach a pod address. For the servers in
`webrtc.iceCredentials.peerTurnUrls` core-elx therefore allocates a relay address
of its own, with its own credential.

## Socket buffers and node settings

A camera keyframe arrives at the relay as one burst of hundreds of packets, and
what does not fit in the socket's receive buffer is lost. The relay asks for 8 MiB
per socket (`webrtc.turnServer.socketBuffers`). Linux grants at most what the node
allows, which is about 208 KiB on many nodes.

Raise the limit on the nodes that run the relay, for example in
`/etc/sysctl.d/90-serviceradar-turn.conf`:

```text
net.core.rmem_max = 8388608
net.core.wmem_max = 8388608
```

Apply it with `sysctl --system` and restart the relay pod. The chart never changes
node settings. The relay works without this, with less room for bursts. At start it
logs the size it asked for and the size the kernel granted.

Kernel buffers count toward the pod's memory limit. The chart therefore sets the
relay's own memory target (`GOMEMLIMIT`) to half of `resources.limits.memory`.

## Which features use it

| Feature | Status |
| --- | --- |
| Camera relay live view (`webNg.cameraRelay.webRTC.enabled`) | Uses the shared ICE credential provider. The browser gets a minted TURN credential; core-elx mints one only for `peerTurnUrls`. |
| Remote desktop (RDP) | Mints TURN credentials from its own Secret (`remoteAccess.desktop.rdp.webRTC.turn`). It can use the chart TURN server only if that Secret holds the same shared secret. See [Remote Access](./remote-access.md#rdp-webrtc-ice-and-turn). |

## Credential model

ServiceRadar uses the TURN REST shared-secret scheme (the scheme coturn calls
`use-auth-secret`). One shared secret is known to web-ng and the TURN relay, and
to core-elx when `peerTurnUrls` is set. Nothing else, including the browser,
ever sees it.

For each WebRTC viewer, the shared ICE credential provider mints a short-lived
credential:

- `username = "<unix_expiry>:<subject>"`, where `<subject>` is a 32-character
  hex digest of the feature, relay session and viewer session. No user or
  session identifier appears in clear text.
- `credential = base64(HMAC-SHA1(shared_secret, username))`. The TURN server
  recomputes it and checks that the expiry has not passed.

web-ng mints the browser's credential (feature `camera_relay`) after core-elx
has assigned the viewer session, and returns it only in that viewer's signaling
response. For the servers in `peerTurnUrls`, core-elx mints its own credential
(feature `camera_relay_peer`). Minting is rate limited to 30
credentials per minute. A browser mint is keyed on the user and the relay
session. A core-elx peer mint is keyed on the actor `core-elx` and the viewer
session, so viewers of one camera do not share that bucket.

An expired credential cannot start a new allocation. A running one may continue
for up to 12 hours after its credential expired, and then the relay ends it.

The shared secret is ServiceRadar-to-itself material: it authenticates
ServiceRadar to its own media relay. It therefore lives in an operator-owned
Kubernetes Secret (or one synced from OpenBao), mounted as a file. It is never
a Helm value, an environment value, or an entry in the unified credential
store. Create it once:

```bash
kubectl -n serviceradar create secret generic serviceradar-webrtc-turn \
  --from-literal=shared-secret="$(openssl rand -hex 32)"
```

The secret must be 32 to 512 printable, non-whitespace bytes. Every component
that mounts the file validates it at startup and refuses to start if it
is missing or malformed. web-ng and core-elx read it again for every credential, so rotating
the Secret takes effect without a restart once the kubelet refreshes the
mount; restart the TURN pod after a rotation, because it reads the secret at
start.

## Helm values

| Value | Default | Meaning |
| --- | --- | --- |
| `webrtc.iceCredentials.backend` | `none` | `none` (STUN only) or `static_secret` (mint TURN credentials). |
| `webrtc.iceCredentials.ttlSeconds` | `600` | Credential lifetime, 60 to 3600 seconds. |
| `webrtc.iceCredentials.staticSecret.existingSecretName` | `""` | The Secret holding the shared secret. Required for `static_secret`. |
| `webrtc.iceCredentials.staticSecret.secretKey` | `shared-secret` | Key inside that Secret. |
| `webrtc.iceCredentials.turnUrls` | `[]` | Extra `turn:`/`turns:` URLs browsers dial (a TURN server you run outside this chart). URLs only, no credentials. |
| `webrtc.iceCredentials.peerTurnUrls` | `[]` | `turn:` URLs of external servers core-elx dials. Not needed for the chart-managed relay. Must be reachable from the pod, with transport omitted or `transport=udp`. `turns:` and `transport=tcp` fail chart render. |
| `webrtc.turnServer.enabled` | `false` | Deploy the chart-managed TURN relay. Requires `backend: static_secret`. |
| `webrtc.media.portRange.min` / `.max` | `20000` / `20499` | UDP ports core-elx binds for camera viewers and remote desktop sessions, one each per pod. Applies with `turnServer.enabled`. |
| `webrtc.turnServer.externalHostname` | `""` | Required. The DNS name browsers dial. |
| `webrtc.turnServer.externalPorts.udp` / `.tcp` / `.tls` | `3478` / `3478` / `5349` | Ports browsers dial. Gateway listeners use them. With `exposure: service` they are the LoadBalancer Service ports. |
| `webrtc.turnServer.exposure` | `gateway` | `gateway` (Gateway API routes) or `service` (the TURN Service is a LoadBalancer). |
| `webrtc.turnServer.gateway.envoyGatewayNamespace` | `envoy-gateway-system` | Namespace of the gateway data-plane pods, admitted by the TURN NetworkPolicy. |
| `webrtc.turnServer.gateway.udp/tcp/tls.parentRefs` | `[]` | Listener references on a gateway this chart does not manage. Empty uses the chart-managed gateway. |
| `webrtc.turnServer.service.type` | `LoadBalancer` | Only `LoadBalancer` is accepted when `exposure: service`. Any other type fails rendering; use `exposure: gateway` instead. |
| `webrtc.turnServer.service.annotations`, `.loadBalancerIP`, `.externalTrafficPolicy` | `{}`, `""`, `Local` | Service tuning for `exposure: service`. |
| `webrtc.turnServer.service.allowedCIDRs` | `["0.0.0.0/0"]` | Client CIDRs admitted to the TURN ports when `exposure: service`. |
| `webrtc.turnServer.tls.enabled` | `false` | Serve TURNS on 5349 for networks that block UDP. |
| `webrtc.turnServer.tls.secretName` | `serviceradar-turn-tls` | TLS Secret for `externalHostname`. |
| `webrtc.turnServer.tls.certManager.issuerRef.kind` / `.name` | `ClusterIssuer` / `""` | When `name` is set, the chart creates a cert-manager Certificate. |
| `webrtc.turnServer.relayPortRange.min` / `.max` | `49160` / `50159` | Relay ports, at most 1000. A browser holds up to three while it connects, so allow at least three per concurrent viewer. |
| `webrtc.turnServer.socketBuffers.receiveBytes` / `.sendBytes` | `8388608` | Kernel buffer the relay asks for on each UDP socket, 65536 to 268435456. See [Socket buffers and node settings](#socket-buffers-and-node-settings). |
| `webrtc.turnServer.dnsCIDRs` | `[]` | DNS servers outside the `kube-system` namespace the relay may query, such as a node-local DNS cache. |
| `webrtc.turnServer.affinity` | `{}` | Kubernetes affinity for the relay pod. |
| `webrtc.turnServer.logLevel` | `info` | `debug`, `info`, `warn` or `error`. |
| `webrtc.turnServer.resources` | 250m CPU / 256Mi request, 2 CPU / 1Gi limit | Container resources. The relay opens one UDP listener per CPU of its limit, at least two. |
| `webrtc.networkPolicy` | disabled | Additive core-elx egress to an external TURN or STUN server. `remoteAccess.desktop.rdp.webRTC.networkPolicy` is an alias; set only one. |

The image comes from `image.registry`, `image.tags.turnRelay` and
`image.digests.turnRelay`, like the other ServiceRadar images.

The chart refuses to render when the backend is unknown, the TTL is out of
range, `static_secret` has no Secret, no browser TURN URL, or neither the chart
relay nor a `peerTurnUrls` entry, a TURN URL carries credentials, the relay is
enabled without an external hostname or without `static_secret`, a port range,
socket buffer size or memory limit is invalid, or a [removed value](#upgrading)
is still set. It also refuses `hostNetwork` for the relay or for core: the relay
never sends to its own address, so it must not share one with a media pod.

The values reach the releases as environment variables:
`SERVICERADAR_WEBRTC_ICE_BACKEND`, `SERVICERADAR_WEBRTC_ICE_CREDENTIAL_TTL_SECONDS`,
`SERVICERADAR_WEBRTC_TURN_SHARED_SECRET_FILE`
(`/etc/serviceradar/webrtc-turn/shared-secret`) and
`SERVICERADAR_WEBRTC_TURN_URLS_JSON`. web-ng gets the external URLs, on
`externalPorts`. core-elx gets the `peerTurnUrls`, and for the chart-managed relay
`SERVICERADAR_WEBRTC_MEDIA_PORT_RANGE` (`20000-20499`) and
`SERVICERADAR_WEBRTC_SINGLE_HOP_TURN_HOST`, which carries `externalHostname` so
that remote desktop peers do not allocate on that server. It also gets
`SERVICERADAR_WEBRTC_RELAY_STATUS_ADDRESS`, the `host:port` from which it
[collects the relay's figures](#monitoring). Without a port range,
viewers bind ephemeral ports. A malformed value stops core-elx at startup.

### Example: chart-managed gateway

```yaml
gatewayApi:
  enabled: true
  mode: managed
  host: serviceradar.example.com

webNg:
  cameraRelay:
    webRTC:
      enabled: true
      iceServers:
        - urls:
            - "stun:stun.example.com:3478"

webrtc:
  iceCredentials:
    backend: static_secret
    staticSecret:
      existingSecretName: serviceradar-webrtc-turn
  turnServer:
    enabled: true
    externalHostname: turn.example.com
    tls:
      enabled: true
      certManager:
        issuerRef:
          name: example-issuer
```

The managed gateway gains `turn-udp` (UDP 3478), `turn-tcp` (TCP 3478) and
`turn-tls` (TLS 5349, passthrough) listeners.

### Example: a shared gateway the chart does not manage

The routes attach to listeners you define on the shared Gateway:

```yaml
webrtc:
  turnServer:
    enabled: true
    externalHostname: turn.example.com
    tls:
      enabled: true
    gateway:
      udp:
        parentRefs:
          - {name: shared-gateway, namespace: gateway-system, sectionName: turn-udp}
      tcp:
        parentRefs:
          - {name: shared-gateway, namespace: gateway-system, sectionName: turn-tcp}
      tls:
        parentRefs:
          - {name: shared-gateway, namespace: gateway-system, sectionName: turn-tls}
```

On that Gateway, add listeners like these and let them admit routes from the
ServiceRadar release namespace:

```yaml
listeners:
  - name: turn-udp
    port: 3478
    protocol: UDP
    allowedRoutes:
      namespaces: {from: All}
  - name: turn-tcp
    port: 3478
    protocol: TCP
    allowedRoutes:
      namespaces: {from: All}
  - name: turn-tls
    hostname: turn.example.com
    port: 5349
    protocol: TLS
    tls:
      mode: Passthrough
    allowedRoutes:
      namespaces: {from: All}
```

Prefer a namespace selector over `from: All` where your gateway policy allows
it.

## Exposing the TURN server

- **Ports.** Open the browser-facing ports at the edge (cloud firewall,
  security group, or on-premises firewall in front of the gateway or load
  balancer): `externalPorts.udp` and `externalPorts.tcp` (both 3478 by
  default) and, with TLS, `externalPorts.tls` (5349 by default). Nothing
  else. The relay port range is never exposed: relay addresses are the TURN
  pod's own address, and the far end of every relayed connection is core-elx
  inside the cluster. The status port, 9478, answers without a login. Only the
  in-cluster headless Service `serviceradar-turn-status` carries it; do not
  publish it.
- **DNS.** Point `externalHostname` (for example `turn.example.com`) at the
  gateway or load balancer address that carries the TURN listeners. The chart
  does not publish this record.
- **Certificate.** The relay terminates TLS itself; the gateway passes TLS
  through. It picks up a renewed certificate without a restart. The certificate must cover `externalHostname`. Use cert-manager
  (`tls.certManager.issuerRef.name`) or create the `kubernetes.io/tls` Secret
  named by `tls.secretName`.
- **TLS on 443.** Some networks allow only TCP 443. A TURNS listener on 443 is
  possible only as a TLS passthrough listener whose hostname does not collide
  with an HTTPS listener on the same port, and only if your gateway supports
  mixing them. If you do this, set `externalPorts.tls: 443` so browsers are
  given the right URL, and test it before relying on it.
- **Load balancers.** With `exposure: service`, the Service publishes
  `externalPorts`. UDP and TCP both default to 3478, so the Service is
  mixed-protocol on one port. That needs Kubernetes 1.26 or later and a
  load-balancer implementation that supports it. Keep
  `externalTrafficPolicy: Local` so `service.allowedCIDRs` sees real client
  addresses.
- **One replica.** The TURN Deployment runs one replica. During an update a second
  pod runs until the first one has stopped.

## Network policy

The chart always renders `serviceradar-turn-media-egress`. It limits the relay pod
to the media ports of the core-elx pods and to DNS in `kube-system` and
`dnsCIDRs`. It is the only policy that gives the relay pod egress: the chart-wide
policies skip the pod. Do not add an egress policy of your own that selects it,
because Kubernetes policies add up.

When `networkPolicy.enabled` is true, the chart adds:

- `serviceradar-turn-ingress`: client ports from the gateway namespace (or
  from `service.allowedCIDRs`), and the relay range and the status port, TCP 9478,
  from core-elx pods.
- `serviceradar-turn-core-egress`: core-elx to the relay range and the status port of the
  TURN pod.
- `serviceradar-turn-media-ingress`: the TURN pod to core-elx's media ports.
- With `networkPolicy.calicoLogDenied.enabled`, Calico variants of the two egress
  policies, ordered just before the final log-and-deny policy. The one for the
  relay ends in its own log-and-deny.

## Monitoring

The relay holds no NATS credentials. Core reads the status of every relay each 30
seconds from the address in `SERVICERADAR_WEBRTC_RELAY_STATUS_ADDRESS`, a
`host:port` whose host resolves to one address per relay. The chart and the Compose
stack set it when their relay is enabled. Without it, core collects nothing and
creates no alert rule for relays. A malformed value stops core at startup.

The figures are stored as metrics of type `webrtc.relay` with the tags
`relay_address`, `pod` and, for the figures of one kind of socket, `socket_class`
(`client_udp`, `relay_udp` or `client_tcp`). Query them with SRQL, also in a
dashboard panel:

```text
in:timeseries_metrics metric_type:"webrtc.relay" metric_name:"webrtc.relay.receive_drop_percent" time:last_1h sort:timestamp:desc
in:timeseries_metrics metric_name:"webrtc.relay.ports_used_percent" time:last_24h bucket:5m agg:max series:tags.relay_address
```

They include `allocations`, `ports_in_use`, `packets_in`, `packets_out`, `bytes_in`,
`bytes_out`, `receive_drops`, `receive_buffer_granted` and `cpu_throttled`, each with
the prefix `webrtc.relay.`. Counters are stored as the increase since the last
collection.

Core creates three alert rules. Each fires on 3 samples in 5 minutes and opens one
warning per relay. Change the limits under **Settings -> Rules**, tab **Alerts**.

| Rule | Fires when | What to do |
| --- | --- | --- |
| `webrtc_relay_receive_drops` | More than 1% of the received datagrams are dropped, per relay and socket class | Raise the [node's socket buffers](#socket-buffers-and-node-settings), then the relay's CPU limit. |
| `webrtc_relay_ports_in_use` | More than 80% of the relay ports are in use | Widen `relayPortRange`. |
| `webrtc_relay_health_unknown` | Core cannot read the relay's status | Check that the relay runs, and that core can reach TCP 9478 on it. The alert names the reason. |

These figures cover the relay only. They do not show packets that a gateway in front
of it drops.

## Upgrading

Releases before the ServiceRadar relay image ran a third-party TURN server, and
core-elx allocated on it. When you upgrade such an install with
`webrtc.turnServer.enabled: true`, the chart fails to render while your values
still set one of these, and names it:

| Removed value | What to do |
| --- | --- |
| `webrtc.turnServer.image` | Delete it. For a private registry, use `image.registry`, `image.tags.turnRelay` or `image.digests.turnRelay`. |
| `webrtc.turnServer.singleHop` | Delete it. core-elx always sends straight to the browser's relay address. |
| `webrtc.turnServer.mediaPeerCIDRs` | Delete it. The relay finds the core-elx pods itself. |
| `webrtc.turnServer.deniedPeerCIDRs` | Delete it. The relay sends to core-elx pods only. |
| `webrtc.turnServer.maxPermissions` | Delete it. |

`helm upgrade --reuse-values` carries the old chart's defaults along, so it fails
with the same message even if you never set these values. Use
`--reset-then-reuse-values`, or pass your values file.

Everything else stays: the Secret, the hostname, ports, routes, certificate and
relay port range. Installs without the chart-managed TURN server, including those
that use an external one, need no change.

If your cluster runs a node-local DNS cache, or DNS outside `kube-system`, add its
address to `dnsCIDRs` before the upgrade. Otherwise the new relay pod does not
become ready where NetworkPolicy is enforced.

Upgrade core, web-ng and the relay together, from one release. While the pods
roll, some viewers fall back to the WebSocket and remote desktop sessions have to
reconnect. The old TURN pod keeps running until the new one has found a core-elx
pod of the new release.

## Docker Compose

The Compose stack has the same relay in the optional `turn` profile. Put the name
browsers can reach the Docker host by in `.env`, and start the profile:

```dotenv
TURN_EXTERNAL_HOSTNAME=turn.example.com
```

```bash
docker compose --profile turn up -d
```

`TURN_EXTERNAL_HOSTNAME` also turns on WebRTC camera viewing in web-ng and the
media port range in core-elx, so set it only together with the profile. The shared
secret is generated on first start, in the `webrtc-turn-secret` volume.

- Open UDP and TCP 3478 on the host, and TCP 5349 for TLS. The relay and media
  ports are not published.
- For TLS, set `TURN_TLS_DIR` to a host directory with the certificate and key,
  readable by UID 10001, and set `TURN_TLS_CERT_FILE` and `TURN_TLS_KEY_FILE` to
  their paths in the container, such as
  `/etc/serviceradar/webrtc-turn-tls/tls.crt` and
  `/etc/serviceradar/webrtc-turn-tls/tls.key`.
- Set `net.core.rmem_max` and `net.core.wmem_max` on the Docker host as described in
  [Socket buffers and node settings](#socket-buffers-and-node-settings).
- The relay shares a Docker network with core-elx and with no other service.
- core-elx collects the relay's figures as in Kubernetes. The relay is named
  `turn-relay` in metrics and alerts. If you set `TURN_EXTERNAL_HOSTNAME` without the
  profile, the alert for unknown health fires.

## Verifying

1. Confirm the signaling response carries minted credentials. In the browser
   developer tools, the response to
   `POST /api/camera-relay-sessions/<id>/webrtc/session` has
   `"ice_credentials": "minted"` and an `ice_servers` entry with `turn:` URLs,
   a `username` and a `credential`.
2. Open a camera from a network outside the cluster, ideally one that blocks
   direct UDP to the cluster (a phone hotspot or a guest network works).
3. Open `chrome://webrtc-internals` (Chrome) or `about:webrtc` (Firefox). The
   selected candidate pair for the camera connection should have a local
   candidate of type `relay`, and the connection state should reach
   `connected` well inside 8 seconds.
4. Check that the relay is ready and sees the allocation:

   ```bash
   kubectl -n serviceradar logs deploy/serviceradar-turn
   kubectl -n serviceradar port-forward deploy/serviceradar-turn 9478:9478
   curl -s http://127.0.0.1:9478/status
   ```

   The status shows open allocations, relayed and dropped packets, and the buffer
   sizes the kernel granted.
5. Confirm the viewer switches to WebRTC once connected. An initial picture
   over WebSocket alone does not confirm TURN connectivity.

There is no setting yet to force relay-only ICE in the browser, so step 2
relies on the network to rule out direct pairs.

## Troubleshooting

| Symptom | Likely cause and fix |
| --- | --- |
| `ice_credentials` is `not_configured` | `webrtc.iceCredentials.backend` is `none`. |
| `ice_credentials` is `unavailable`, and web-ng or core-elx logs `WebRTC ICE credential mint failed: backend=... feature=... reason=...` | The provider could not mint credentials (for example, the secret file vanished). The viewer gets STUN only and uses WebSocket playback if a direct connection fails. The log names the backend and reason and never includes the shared secret. |
| `ice_credentials` is `rate_limited`, and the same warning names `reason=:rate_limited` | More than 30 browser mints per minute for one user and relay session, usually a reconnect loop. core-elx peer mints are limited per viewer session, so viewers of one camera do not share that bucket. |
| web-ng or core-elx will not start, naming the WebRTC configuration | The secret file is missing or not 32 to 512 printable bytes, a TURN URL is malformed, or the TTL is out of range. |
| The browser reports authentication failures (401) from the TURN server | The relay and ServiceRadar disagree on the secret: they mount different Secrets, or the Secret was rotated and the TURN pod was not restarted. |
| Authentication fails only after some minutes, or intermittently | Clock skew. The username carries an expiry checked against the TURN server's clock. Keep node clocks NTP-synced. |
| No relay candidates at all in `webrtc-internals` | The browser cannot reach `externalHostname` on 3478: DNS, the edge firewall, or the gateway listener. Test with TLS 5349 if UDP is blocked. |
| TURNS fails with a certificate error | The certificate does not cover `externalHostname`, or the gateway terminates TLS instead of passing it through. |
| Relay candidates exist but the pair never connects | A NetworkPolicy or Calico policy blocks the relay ports or the media ports between core-elx and the TURN pod. Check `networkPolicy` and the policies listed above. |
| The alert `webrtc_relay_health_unknown` is open | See [Monitoring](#monitoring). |
| Works for a few viewers, then new viewers fall back | The relay port range is exhausted. Widen `relayPortRange` (at least three ports per concurrent viewer). |
| New camera viewers fall back, or remote desktop sessions fail to open, with `webrtc_capacity` | core-elx has no free media port. Widen `webrtc.media.portRange`. |
| The TURN pod runs but is not ready | It cannot resolve `serviceradar-webrtc-media`. Its log has the DNS error. Check that a core-elx pod of the same release is running, and set `dnsCIDRs` if the cluster's DNS is not in `kube-system`. |
| Picture breaks up at every keyframe, and the status shows receive-buffer drops | The node caps the socket buffers. See [Socket buffers and node settings](#socket-buffers-and-node-settings). |
| Viewers still use WebSocket after the WebRTC media deadline | Work through the rows above in order, starting with the signaling response. |
