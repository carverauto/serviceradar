## ADDED Requirements

### Requirement: BMP Peer Session State
The BMP collector SHALL publish BMP Peer Up and Peer Down notifications to NATS JetStream, and EventWriter SHALL maintain a current-state record per BGP session keyed by router address, peer address and peer ASN.
Each published notification SHALL carry:
- the router address, peer address, peer BGP ID and peer ASN;
- the local ASN when present;
- the new state, the reason code, and the time of the notification.

Each session record SHALL hold:
- the state and the time of the last transition;
- the last reason code;
- the joined device and interface, when the join is unambiguous.

Replayed Peer Up notifications SHALL NOT create duplicate records. A session with
no notification for longer than the configured staleness horizon SHALL be
reported `unknown`.

#### Scenario: Peer Down recorded
- **WHEN** a monitored router reports Peer Down for a session to peer ASN 64500
- **THEN** a `peer_down` event is stored and promoted to OCSF
- **AND** the session record for that router, peer address and ASN shows state `down`, with the transition time and reason

#### Scenario: Collector restart replays sessions
- **WHEN** the BMP connection re-establishes and the router replays Peer Up for every established session
- **THEN** each session record shows `up`
- **AND** no duplicate session records exist

#### Scenario: Session joined to an egress interface
- **WHEN** the router address belongs to a known device, and the peer address falls in exactly one subnet on that device's interfaces
- **THEN** the session record references that device and interface

#### Scenario: Ambiguous interface match
- **WHEN** the peer address falls in subnets on more than one of the device's interfaces
- **THEN** the session record is stored without an interface reference
- **AND** the record is marked ambiguous
