## ADDED Requirements

### Requirement: BMP Peer Session State
The BMP collector SHALL publish BMP Peer Up and Peer Down notifications on `arancini.peers.>`, and the state of each router's BMP connection on `arancini.routers.>`, to NATS JetStream. Both subject families SHALL be bound to the collector's JetStream stream, and the collector's publish permissions SHALL be extended by exactly those two subject families. EventWriter SHALL consume both, and SHALL maintain a current-state record per BGP session keyed by router address, BMP peer type, peer distinguisher, peer address and peer ASN.
Each published peer notification SHALL carry:
- the router address, BMP peer type, peer distinguisher, peer address, peer BGP ID and peer ASN;
- the local ASN when present;
- the new state, the reason code, and the time of the notification;
- the connection id of the BMP connection it was received on.

The collector SHALL publish a router's connection as `connected` on BMP
Initiation and periodically while the connection stays up, and as `disconnected`
on Termination or connection loss. Every connection message SHALL carry a
connection id that the collector generates for each accepted BMP connection;
periodic messages SHALL repeat the current id.

Each session record SHALL hold:
- the last reported state, the time of the last transition and the last reason code;
- a confidence of `live` or `unknown`;
- the joined device and interface, when the join is unambiguous.

A session's confidence SHALL be `live` while its router's current BMP connection
is up and the session has reported a Peer Up or a transition on that connection,
however long it then goes without a transition. A `connected` message with a new
connection id for a router SHALL make every session of that router `unknown`,
whether or not a `disconnected` was delivered, and SHALL make that id the
router's current connection. While the router's current connection is `connected`,
a `connected` or `heartbeat` message repeating the current id SHALL refresh
liveness without changing any session; when liveness has lapsed (`lapsed`),
non-stale liveness resuming on that same connection id SHALL return the router
to `connected` and restore sessions from that connection id to `live`. The
session projector SHALL discard any router event or peer notification whose
connection id is not the router's current connection, unless JetStream
`stream_seq` ordering proves an arriving peer notification belongs to a newer
connection whose router `connected` event has not yet been applied. When the
router disconnects, or its periodic connection messages stop, every session of
that router SHALL become `unknown` and keep its last reported state. Replayed
Peer Up notifications SHALL NOT create duplicate records. A session record SHALL
be retired after it has been down or `unknown` continuously for 7 days, or when
its router device is deleted (non-merge deletion; merge tombstones re-join to
the surviving device instead of retiring). A committed session change that adds
or retires a BMP egress edge SHALL trigger the existing egress stitch
reconciliation for the device that owns the interface, after commit, as
inventory changes do.

#### Scenario: Peer Down recorded
- **WHEN** a monitored router reports Peer Down for a session to peer ASN 64500
- **THEN** a `peer_down` event is stored and promoted to OCSF
- **AND** the session record shows state `down`, with the transition time and reason

#### Scenario: Stable session stays live
- **WHEN** a session has been established for a week without a transition, and its router's BMP connection is up
- **THEN** the session record shows `up` with confidence `live`

#### Scenario: Router connection message delivered
- **WHEN** the BMP collector publishes a `disconnected` message on `arancini.routers.<router_ip>`
- **THEN** NATS accepts the publish into the collector's stream
- **AND** EventWriter consumes it and marks that router's sessions `unknown`

#### Scenario: Router disconnects
- **WHEN** a router's BMP connection is lost
- **THEN** every session record of that router has confidence `unknown`
- **AND** each keeps its last reported state

#### Scenario: Collector restart replays sessions
- **WHEN** the BMP connection re-establishes and the router replays Peer Up for every established session
- **THEN** each replayed session record shows `up` with confidence `live`
- **AND** no duplicate session records exist

#### Scenario: Reconnect without replay
- **WHEN** a router reconnects and the collector publishes `connected` with a new connection id, but the router does not replay Peer Up for a session that was `up` before
- **THEN** that session record keeps confidence `unknown`
- **AND** it becomes `live` only when the router reports Peer Up or another transition for it

#### Scenario: Reconnect without a delivered disconnect
- **WHEN** the collector restarts without publishing `disconnected`, and the router reconnects before its liveness deadline, producing `connected` with a new connection id
- **THEN** every session record of that router has confidence `unknown` until the router reports it on the new connection

#### Scenario: Event from an earlier connection
- **WHEN** a Peer Up or a `disconnected` carrying the connection id of an earlier connection is delivered after the router's current connection was established
- **THEN** the event is discarded
- **AND** no session record changes

#### Scenario: First session on an inventoried interface
- **WHEN** a Peer Up creates the first session to ASN 64500 on an interface of a known device, and no Horizon snapshot has arrived
- **THEN** egress stitch reconciliation runs for that device after the session is committed
- **AND** the interface gains an edge to `asn:64500` with source `bmp`

#### Scenario: Heartbeat
- **WHEN** the collector publishes a periodic `connected` or `heartbeat` message repeating the router's current connection id while the router connection is `connected`
- **THEN** no session record changes

#### Scenario: Lapsed liveness resumes on same connection
- **WHEN** a router's liveness lapses (marking its connection `lapsed` and its sessions `unknown`), and a non-stale `connected` or `heartbeat` message later arrives with the same connection id
- **THEN** the router connection returns to `connected`
- **AND** sessions from that connection id return to confidence `live`

#### Scenario: Same neighbour in two VRFs
- **WHEN** a router reports sessions to the same peer address and ASN under two different peer distinguishers
- **THEN** two separate session records exist

#### Scenario: Session joined to an egress interface
- **WHEN** the router address belongs to a known device, and the peer address falls in exactly one subnet on that device's interfaces
- **THEN** the session record references that device and interface

#### Scenario: Ambiguous interface match
- **WHEN** the peer address falls in subnets on more than one of the device's interfaces
- **THEN** the session record is stored without an interface reference
- **AND** the record is marked `ambiguous` with the sorted candidate interface UIDs

#### Scenario: Ambiguous router device match
- **WHEN** the router address belongs to more than one active inventory device
- **THEN** the session record is stored without a device or interface reference
- **AND** the record is marked `router_ambiguous` with the sorted candidate device UIDs
