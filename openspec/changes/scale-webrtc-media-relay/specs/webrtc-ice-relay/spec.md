## MODIFIED Requirements

### Requirement: Optional chart-managed TURN server
The Helm chart SHALL offer an optional TURN server, disabled by default.
When enabled, it SHALL expose UDP and TCP 3478 and, optionally, TLS 5349 to clients in one of three ways: all through a LoadBalancer Service whose ports are `externalPorts`, all through the shared Gateway API gateway, or UDP through a dedicated LoadBalancer Service with TCP and TLS through the shared gateway. `service.type` other than LoadBalancer SHALL fail rendering and direct the operator to gateway exposure.
Its relay port range SHALL be bounded and reachable only from inside the cluster.
It SHALL require an explicit external hostname, `webrtc.turnServer.externalHostname`, and authenticate with the same shared-secret Secret as the `static_secret` backend.
It SHALL accept an optional `webrtc.turnServer.udpExternalHostname`, defaulting to `externalHostname`. The UDP TURN URL SHALL use `udpExternalHostname`; the TCP and TLS TURN URLs SHALL use `externalHostname`. Rendering a dedicated UDP LoadBalancer Service next to the shared gateway SHALL fail when `udpExternalHostname` is not set.
It SHALL relay only to the current addresses of media-serving pods, on the configured media port range, and SHALL deny every other destination, including loopback, link-local, RFC 1918, CGNAT, ULA, public and cluster addresses.
Relayed media SHALL cross the TURN server once: the media-serving peer SHALL send from its own media socket to the browser's relay address and SHALL NOT hold an allocation on that server.

Rendering SHALL fail, naming the value, when the TURN server is enabled together with a value that an earlier chart accepted for it and this one no longer has, and when the TURN server or core is configured for the host network.

#### Scenario: Upgrade with a removed value
- **GIVEN** an install with the TURN server enabled whose values still set `webrtc.turnServer.singleHop`
- **WHEN** the chart is upgraded
- **THEN** rendering SHALL fail with an error naming `webrtc.turnServer.singleHop`

#### Scenario: External TURN server only
- **GIVEN** an install that uses `turnUrls` and `peerTurnUrls` without the chart-managed TURN server
- **WHEN** the chart is upgraded
- **THEN** both peers SHALL still allocate on the external server

#### Scenario: Enabled without an external hostname
- **WHEN** an operator enables the TURN server without setting its external hostname
- **THEN** chart rendering SHALL fail with an error naming the missing value

#### Scenario: Split exposure without a UDP hostname
- **WHEN** an operator exposes UDP through a dedicated LoadBalancer Service and TCP and TLS through the shared gateway without setting `udpExternalHostname`
- **THEN** chart rendering SHALL fail with an error naming `udpExternalHostname`

#### Scenario: Split exposure with a UDP hostname
- **GIVEN** UDP exposed through a dedicated LoadBalancer Service and TCP and TLS through the shared gateway, with `udpExternalHostname` set
- **WHEN** a viewer receives its ICE servers
- **THEN** the UDP TURN URL SHALL name `udpExternalHostname`
- **AND** the TCP and TLS TURN URLs SHALL name `externalHostname`

#### Scenario: Relay to an unrelated cluster address is refused
- **GIVEN** the chart-managed TURN server is running
- **WHEN** an authenticated client requests a relay permission for a cluster address that is not a media-serving pod
- **THEN** the TURN server SHALL refuse the permission

#### Scenario: Relay to core-elx's media address is permitted
- **GIVEN** the chart-managed TURN server is running and core-elx serves media
- **WHEN** a browser that can use only relay candidates starts a camera viewer
- **THEN** the TURN server SHALL grant the permission for the core-elx pod address
- **AND** the selected pair SHALL be the browser's relay candidate and a core-elx host candidate inside the media port range
- **AND** core-elx SHALL hold no TURN allocation for that viewer

## ADDED Requirements

### Requirement: Relay destinations are enforced twice
The TURN server SHALL check every relayed datagram's destination address and port against the current media-serving pods and the media port range, and SHALL refresh that set at runtime as media pods come and go.
The chart SHALL also render, whether or not chart-wide network policy is enabled, a NetworkPolicy that limits the TURN pods' egress to the media-serving pods' UDP media range and DNS in `kube-system` or on operator-declared servers, and no other chart policy SHALL add egress to the TURN pods.
When the set of media pods cannot be resolved, the server SHALL keep the last known set for a bounded time, then refuse new permissions, and shortly afterwards stop relaying to that set.

#### Scenario: Port outside the media range
- **GIVEN** an authenticated client holds a permission for a media-serving pod
- **WHEN** it sends data to a port of that pod outside the media range
- **THEN** the TURN server SHALL discard the datagram and count it

#### Scenario: Network plugin does not enforce policy
- **GIVEN** a cluster whose network plugin ignores NetworkPolicy
- **WHEN** an authenticated client requests a permission for a pod that does not serve media
- **THEN** the TURN server SHALL still refuse it

#### Scenario: A media pod is replaced
- **GIVEN** a media pod is replaced by one with a new address
- **WHEN** a viewer starts on the new pod
- **THEN** the relay SHALL admit the new address without a restart
- **AND** SHALL refuse new permissions for the old address

#### Scenario: Chart-wide egress does not widen the relay
- **GIVEN** chart-wide network policy is enabled with same-namespace egress allowed
- **WHEN** the chart is rendered with the TURN server enabled
- **THEN** no rendered policy other than the TURN server's own SHALL select the TURN pods for egress

### Requirement: Relay receive capacity scales with CPU
The TURN server SHALL read its client UDP port with several `SO_REUSEPORT` sockets, each with its own reader, and SHALL request a configurable kernel receive buffer for client and relay sockets.
It SHALL report the listener count and the buffer size the kernel granted.

#### Scenario: Keyframe burst from several cameras
- **GIVEN** a TURN pod at or below its rated viewer count
- **WHEN** keyframes of several cameras arrive in the same moment
- **THEN** the TURN server SHALL drop no more than 0.1% of the datagrams

#### Scenario: Kernel grants a smaller buffer
- **GIVEN** a configured receive buffer above the node's `net.core.rmem_max`
- **WHEN** the TURN server starts
- **THEN** it SHALL log the requested and granted sizes
- **AND** SHALL keep running with the granted size

### Requirement: Several TURN replicas by default
The chart SHALL run three TURN server replicas by default when the TURN server is enabled, and a viewer's relay SHALL work on whichever replica holds its allocation.
Replicas SHALL be spread across nodes, protected by a PodDisruptionBudget that allows at most one voluntary disruption at a time, and rolled with `maxUnavailable: 0` and `maxSurge: 1`.
The Docker Compose stack SHALL run one TURN server.

#### Scenario: Two viewers land on different replicas
- **GIVEN** the default replicas
- **WHEN** two relay-only viewers of one camera are balanced to different replicas
- **THEN** both SHALL receive media from the same media-serving pod

#### Scenario: Default install on several nodes
- **GIVEN** a cluster with at least three schedulable nodes
- **WHEN** the TURN server is enabled with default values
- **THEN** three replicas SHALL run on three different nodes

#### Scenario: Cluster with fewer nodes than replicas
- **GIVEN** a cluster with one schedulable node
- **WHEN** the TURN server is enabled or rolled with default values
- **THEN** every replica SHALL be scheduled

### Requirement: One client flow stays on one replica
Every datagram of one client source address and port SHALL reach the replica that holds its allocation for as long as that replica is serving, both through the shared gateway's UDP listener and through a dedicated LoadBalancer Service.
A client whose source port changes SHALL be treated as a new flow and SHALL recover by an ICE restart with a new allocation on any replica.
Credentials SHALL be valid on every replica.

#### Scenario: Viewer behind the shared gateway
- **GIVEN** three replicas behind the shared gateway's UDP 3478 listener
- **WHEN** a relayed viewer plays for longer than the gateway's UDP idle timeout
- **THEN** all its datagrams SHALL reach the replica that created its allocation

#### Scenario: NAT assigns a new source port
- **GIVEN** a relayed viewer whose NAT changes its source port during playback
- **WHEN** its datagrams reach a replica without its allocation
- **THEN** the viewer SHALL recover through an ICE restart without a new camera session

### Requirement: Viewers survive the loss of a replica
A replica that receives a termination signal SHALL refuse new allocations, report that it is draining, and keep relaying live allocations until they end or the drain time passes.
The system SHALL restart ICE for the viewers of a draining replica, spread over the drain time, and SHALL restart ICE for a viewer whose relay path fails without warning.
An ICE restart SHALL keep the camera session, the peer connection and the authorization of the viewer. The player SHALL use websocket playback only when the restart does not connect within its deadline.

#### Scenario: Rolling update behind a dedicated LoadBalancer
- **GIVEN** relayed viewers on a replica that is being replaced
- **AND** a load balancer that keeps flows to an endpoint that is terminating and still serving
- **WHEN** the replica drains
- **THEN** each viewer SHALL move to another replica by an ICE restart before the replica stops

#### Scenario: Rolling update behind the shared gateway
- **GIVEN** a gateway that moves the flows of a terminating endpoint to another replica at once
- **WHEN** a replica starts to terminate
- **THEN** its viewers SHALL reconnect by an ICE restart
- **AND** no operator or user action SHALL be needed

#### Scenario: Replica is killed
- **GIVEN** a replica that stops without draining
- **WHEN** its viewers lose their relay path
- **THEN** each viewer SHALL restart ICE with a new allocation on a remaining replica

### Requirement: Relay loss and load are measured
The system SHALL publish, per TURN pod and through JetStream under `metrics.timeseries.webrtc`, receive-buffer drops split by client port and relay ports, relayed packets and bytes in each direction, open allocations, relay ports in use, and CPU throttling.
It SHALL alert when the drop share of received datagrams or the share of relay ports in use crosses an operator-set threshold.
The TURN pod SHALL NOT hold NATS credentials; core SHALL collect the figures from the pods, each pod once per interval however many core replicas run.
Without a configured relay, core SHALL collect nothing and SHALL NOT create the relay's alert rules.

#### Scenario: Receive buffer overflows
- **GIVEN** a TURN pod whose client-port sockets drop datagrams above the threshold for the alert window
- **WHEN** the next samples are ingested
- **THEN** an alert SHALL name the pod, the drop share and the socket class

#### Scenario: Relay statistics are unavailable
- **WHEN** core cannot collect figures from a TURN pod for three intervals
- **THEN** the relay health SHALL be reported as unknown rather than healthy

#### Scenario: Relay process restarts
- **GIVEN** a TURN pod whose counters start at zero again after a restart
- **WHEN** core collects its figures
- **THEN** the published increase SHALL be what the relay counted since its restart, and never negative

#### Scenario: Relay leaves service with an open alert
- **GIVEN** an open alert for a TURN pod
- **WHEN** the pod is replaced and its address no longer resolves
- **THEN** the alert SHALL close without operator action

### Requirement: Relay parity outside Kubernetes
The Docker Compose stack SHALL offer the TURN server as an optional profile with the same credential scheme, port bounds, receive settings and metrics as the chart.
The relay container SHALL share a network only with the media-serving container.

#### Scenario: Compose relay cannot reach the database
- **GIVEN** the Compose TURN profile is enabled
- **WHEN** an authenticated client requests a permission for the database container's address
- **THEN** the TURN server SHALL refuse it

### Requirement: Media path in front of the relay is loss-aware
The chart SHALL offer a dedicated LoadBalancer Service for the relay's UDP port, reached through `udpExternalHostname`, while TCP and TLS relay stay on the shared gateway under `externalHostname`.
Media senders SHALL pace keyframes.
The system SHALL report receive-buffer errors of the shared gateway separately from those of the relay when it can read them, and documentation SHALL state that relay metrics do not show loss in the gateway.

#### Scenario: Dedicated load balancer for media
- **GIVEN** `udpExternalHostname` resolves to the dedicated UDP Service and `externalHostname` to the shared gateway
- **WHEN** an operator enables the dedicated UDP Service and keeps TLS relay on the shared gateway
- **THEN** relayed UDP media SHALL NOT pass through the shared gateway
- **AND** clients on networks that block UDP SHALL still reach the relay over TLS

#### Scenario: Gateway drops datagrams
- **GIVEN** relayed media through the shared gateway
- **WHEN** the gateway's sockets drop datagrams and the relay's do not
- **THEN** the alert SHALL name the gateway and not the relay
