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

TURN lets WebRTC connect through the cluster boundary. Both peers allocate
a relay address on one TURN server, and media flows through it:

```mermaid
flowchart LR
  Browser([Browser viewer])

  subgraph Cluster["Kubernetes cluster"]
    GW["Gateway / LoadBalancer<br/>UDP+TCP 3478, TLS 5349"]
    TURN["serviceradar-turn (eturnal)<br/>relay ports: pod IP only"]
    Web["web-ng<br/>signaling + browser credentials"]
    Core["core-elx (serviceradar-core)<br/>ExWebRTC peer + peer credentials"]
    Secret[("Kubernetes Secret<br/>TURN shared secret")]
  end

  Browser -->|HTTPS signaling| Web
  Web <-->|ERTS RPC| Core
  Browser <-->|TURN client| GW --> TURN
  Core <-->|TURN client, in-cluster Service| TURN
  Secret -.->|mounted file| Web
  Secret -.->|mounted file| Core
  Secret -.->|mounted file| TURN
```

The working candidate pair is the browser's relay allocation paired with
core-elx's relay allocation, both on the same TURN pod. Host and
server-reflexive pairs are still tried first, so a viewer on a network that can
reach the peer directly does not use the relay. With
[single hop](#single-hop), core-elx holds no allocation and sends straight to
the browser's relay address.

core-elx spreads the packets of a large video frame over up to 50 ms. Sent all
at once, a high-resolution keyframe can overflow the TURN server's receive
buffer, which then drops packets of every camera it is relaying.

## Single hop

By default every relayed packet crosses the TURN server twice: core-elx sends it
to its own allocation, which forwards it to the browser's allocation on the same
pod. `webrtc.turnServer.singleHop: true` removes the first crossing. core-elx
binds one UDP port per camera viewer or remote desktop session inside
`webrtc.media.portRange` and sends straight to the browser's relay address. The
relay does half the work and needs about three ports per viewer instead of four.

```yaml
webrtc:
  turnServer:
    singleHop: true
    # The pod network(s) core-elx runs in.
    mediaPeerCIDRs: ["192.0.2.0/24"]
```

What changes:

- The TURN server relays to `mediaPeerCIDRs` and to nothing else.
- eturnal checks the address of a peer, not its port. A NetworkPolicy,
  `serviceradar-turn-media-egress`, therefore limits the TURN pod's egress to the
  media ports of the core-elx pods. It is rendered even when
  `networkPolicy.enabled` is false. **Your network plugin must enforce
  NetworkPolicy.** An init container (`check-egress`) tests this each time the pod
  starts: while the pod can reach the Kubernetes API, it logs the reason every
  few seconds and the TURN pod does not become ready.
- core-elx mints no credential for the chart-managed server and, unless
  `peerTurnUrls` names a relay outside the cluster, does not mount the shared
  secret. If `peerTurnUrls` is set, core-elx still allocates there, because such
  a relay cannot reach a pod address.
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

Turning the switch on or off restarts the TURN pod and rolls core-elx. Open
camera viewers fall back to the WebSocket while that happens; remote desktop
sessions have to reconnect.

## Which features use it

| Feature | Status |
| --- | --- |
| Camera relay live view (`webNg.cameraRelay.webRTC.enabled`) | Uses the shared ICE credential provider. Browser and core-elx each get their own minted TURN credentials. |
| Remote desktop (RDP) | Mints TURN credentials from its own Secret (`remoteAccess.desktop.rdp.webRTC.turn`). It can use the chart TURN server only if that Secret holds the same shared secret. See [Remote Access](./remote-access.md#rdp-webrtc-ice-and-turn). |

## Credential model

ServiceRadar uses the TURN REST shared-secret scheme (the scheme coturn calls
`use-auth-secret` and eturnal calls `secret`). One shared secret is known to
web-ng, core-elx and the TURN server. Nothing else, including the browser,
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
response. core-elx mints its own credential (feature `camera_relay_peer`) for
its peer, against the in-cluster TURN Service. Minting is rate limited to 30
credentials per minute. A browser mint is keyed on the user and the relay
session. A core-elx peer mint is keyed on the actor `core-elx` and the viewer
session, so viewers of one camera do not share that bucket.

The shared secret is ServiceRadar-to-itself material: it authenticates
ServiceRadar to its own media relay. It therefore lives in an operator-owned
Kubernetes Secret (or one synced from OpenBao), mounted as a file. It is never
a Helm value, an environment value, or an entry in the unified credential
store. Create it once:

```bash
kubectl -n serviceradar create secret generic serviceradar-webrtc-turn \
  --from-literal=shared-secret="$(openssl rand -hex 32)"
```

The secret must be 32 to 512 printable, non-whitespace bytes. web-ng and
core-elx validate the mounted file at startup and refuse to start if it is
missing or malformed. The file is read again for every credential, so rotating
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
| `webrtc.iceCredentials.peerTurnUrls` | `[]` | Extra `turn:` URLs core-elx dials. Must be reachable from the pod, with transport omitted or `transport=udp`. `turns:` and `transport=tcp` fail chart render. |
| `webrtc.turnServer.enabled` | `false` | Deploy the chart-managed TURN server (eturnal). Requires `backend: static_secret`. |
| `webrtc.turnServer.singleHop` | `false` | Let core-elx send straight to the browser's relay address. See [Single hop](#single-hop). |
| `webrtc.turnServer.mediaPeerCIDRs` | `[]` | Pod networks core-elx runs in, the only peers the TURN server relays to. Required with `singleHop`; a `/0` network fails chart render. |
| `webrtc.media.portRange.min` / `.max` | `20000` / `20499` | UDP ports core-elx binds for camera viewers and remote desktop sessions, one each per pod. Applies with `singleHop`. |
| `webrtc.turnServer.image.repository` / `.tag` | `ghcr.io/processone/eturnal` / `1.12.3` | TURN server image. |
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
| `webrtc.turnServer.relayPortRange.min` / `.max` | `49160` / `50159` | Relay ports, at most 1000. Budget about four per concurrent viewer, three with `singleHop`. |
| `webrtc.turnServer.deniedPeerCIDRs` | `[]` | Extra peer networks to refuse, on top of eturnal's `recommended` list. Fails chart render with `singleHop`, which refuses everything outside `mediaPeerCIDRs`. |
| `webrtc.turnServer.affinity` | `{}` | Kubernetes affinity for the TURN pod. Use it to keep live video off nodes that stall. |
| `webrtc.turnServer.maxPermissions` | `10` | eturnal `max_permissions` per username. |
| `webrtc.turnServer.logLevel` | `info` | eturnal log level. |
| `webrtc.turnServer.resources` | 250m CPU / 256Mi request, 1Gi limit | Container resources. |
| `webrtc.networkPolicy` | disabled | Additive core-elx egress to an external TURN or STUN server. `remoteAccess.desktop.rdp.webRTC.networkPolicy` is an alias; set only one. |

The chart refuses to render when the backend is unknown, the TTL is out of
range, `static_secret` has no Secret, no browser TURN URL, no core-elx TURN URL
(when `singleHop` is false), a TURN URL carries credentials, the TURN server is
enabled without an external hostname or without `static_secret`, or `singleHop`
is set without valid non-catch-all `mediaPeerCIDRs`, with `deniedPeerCIDRs`, or
with `webrtc.media.portRange` outside `1025..65535`.

The values reach the releases as environment variables:
`SERVICERADAR_WEBRTC_ICE_BACKEND`, `SERVICERADAR_WEBRTC_ICE_CREDENTIAL_TTL_SECONDS`,
`SERVICERADAR_WEBRTC_TURN_SHARED_SECRET_FILE`
(`/etc/serviceradar/webrtc-turn/shared-secret`) and
`SERVICERADAR_WEBRTC_TURN_URLS_JSON`. web-ng gets the external URLs, on
`externalPorts`. core-elx gets
`turn:<release>-turn.<namespace>.svc.cluster.local:<port>?transport=udp`.
With `exposure: gateway` that port is 3478, the pod listen port, because the
Service is ClusterIP on 3478. With `exposure: service` that port is
`externalPorts.udp`, the LoadBalancer Service port. kube-proxy forwards it to
the pod, which still listens on 3478, and the core egress NetworkPolicy stays
on UDP 3478.

With `singleHop`, core-elx gets no URL of the chart-managed server. It gets
`SERVICERADAR_WEBRTC_MEDIA_PORT_RANGE` (`20000-20499`) and
`SERVICERADAR_WEBRTC_MEDIA_CIDRS` (comma separated) instead. When they are unset,
viewers bind ephemeral ports on every address. A malformed value stops core-elx at
startup. `SERVICERADAR_WEBRTC_SINGLE_HOP_TURN_HOST` carries `externalHostname`, so
that remote desktop peers do not allocate on that server.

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
  inside the cluster.
- **DNS.** Point `externalHostname` (for example `turn.example.com`) at the
  gateway or load balancer address that carries the TURN listeners. The chart
  does not publish this record.
- **Certificate.** eturnal terminates TLS itself; the gateway passes TLS
  through. The certificate must cover `externalHostname`. Use cert-manager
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
- **One replica.** The TURN Deployment runs one replica on purpose. The
  browser's allocation and core-elx's allocation must be on the same pod,
  because the pod refuses to relay to any other private address.

## Network policy

When `networkPolicy.enabled` is true, the chart adds:

- `serviceradar-turn-ingress`: client ports from the gateway namespace (or
  from `service.allowedCIDRs`), UDP 3478 and the relay range from
  `serviceradar-core` pods, and the relay range from the TURN pod itself.
- `serviceradar-turn-core-egress`: core-elx to the TURN pod on UDP 3478 and the
  relay range.
- `serviceradar-turn-relay-egress`: the TURN pod to itself on the relay range,
  so relay-to-relay media still flows when same-namespace egress is off.
- With `networkPolicy.calicoLogDenied.enabled`, Calico `Allow` rules for that
  core-elx egress and for the TURN pod's relay egress, ordered just before the
  final log-and-deny policy.

The TURN server also refuses to relay to eturnal's `recommended` networks
(RFC 1918, loopback, link-local, CGNAT, ULA and similar) and to
`deniedPeerCIDRs`. The one private address it allows is its own relay address.
Add your pod and service CIDRs to `deniedPeerCIDRs` if they fall outside the
recommended list.

With `singleHop`, the policies differ:

- `serviceradar-turn-media-egress` replaces `serviceradar-turn-relay-egress`. It is
  always rendered, and it is the only policy that gives the TURN pod egress: the
  chart-wide policies skip the pod. Do not add an egress policy of your own that
  selects it, because Kubernetes policies add up.
- `serviceradar-turn-media-ingress` admits the TURN pod to core-elx's media ports.
- UDP 3478 is closed between core-elx and the TURN pod, and so is the TURN pod's
  path to itself.
- The Calico variant of the egress policy ends in log-and-deny.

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
4. Check the TURN server sees the allocations:

   ```bash
   kubectl -n serviceradar logs deploy/serviceradar-turn
   ```

   Each viewer should open TURN sessions from two client addresses: the
   gateway's (browser side) and a core-elx pod's (peer side). Raise
   `webrtc.turnServer.logLevel` to `debug` if the default level is too quiet.
   With `singleHop` there is only the browser side.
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
| eturnal logs authentication failures (401) | The TURN server and ServiceRadar disagree on the secret: they mount different Secrets, or the Secret was rotated and the TURN pod was not restarted. |
| Authentication fails only after some minutes, or intermittently | Clock skew. The username carries an expiry checked against the TURN server's clock. Keep node clocks NTP-synced. |
| No relay candidates at all in `webrtc-internals` | The browser cannot reach `externalHostname` on 3478: DNS, the edge firewall, or the gateway listener. Test with TLS 5349 if UDP is blocked. |
| TURNS fails with a certificate error | The certificate does not cover `externalHostname`, or the gateway terminates TLS instead of passing it through. |
| Relay candidates exist but the pair never connects | A NetworkPolicy or Calico policy blocks core-elx to the TURN pod, or the relay ports. Check `networkPolicy` and the policies listed above. |
| Works for a few viewers, then new viewers fall back | The relay port range is exhausted. Widen `relayPortRange` (about four ports per concurrent viewer, or three with `singleHop`). |
| New camera viewers fall back, or remote desktop sessions fail to open, with `webrtc_capacity` | core-elx has no free media port. Widen `webrtc.media.portRange`. |
| New camera viewers fall back, or remote desktop sessions fail to open, with `no_webrtc_media_address` | No address of the core-elx pod is inside `mediaPeerCIDRs`. Set it to the pod network. |
| The TURN pod stays in `Init` and `check-egress` logs that the NetworkPolicy is not enforced | The network plugin ignores NetworkPolicy, or another policy gives the pod egress. Fix that, or turn `singleHop` off. |
| Viewers still use WebSocket after the WebRTC media deadline | Work through the rows above in order, starting with the signaling response. |
