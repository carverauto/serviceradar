## ADDED Requirements

### Requirement: The app can read what is connected to a device
The system SHALL return, for one device, at most 64 neighbours from the current Atlas map, each once, with name, state, and its links.
Each link SHALL say whether it is a cable link, an attachment, a hosted guest or only probable, the ports on both ends when known, whether it is current or only last known, and when it was last seen when that is known.
The answer SHALL carry the total number of neighbours and the time at which the map last changed, and SHALL list offline neighbours first.
The system MUST leave out links to external networks, logical links such as tunnels, and neighbours without a live device in the inventory, and MUST NOT count them in the total.
The system MUST require the same permissions as the Atlas map on the web, and MUST read the neighbours without a graph database request.
Bootstrap SHALL report whether Atlas is available to the user.

#### Scenario: Switch is offline
- **GIVEN** a switch that is offline and has clients attached
- **WHEN** the app asks for its neighbours
- **THEN** the attached clients are listed with their state
- **AND** links that are no longer confirmed are marked as last known, with their time

#### Scenario: More neighbours than fit
- **GIVEN** a device with 200 neighbours of which 10 are offline
- **WHEN** the app asks for its neighbours
- **THEN** 64 are returned, the 10 offline ones first, with the total 200

#### Scenario: Two links to the same neighbour
- **GIVEN** two switches with two cables between them
- **WHEN** the app asks for the neighbours of one of them
- **THEN** the other switch is listed once with two links, and counts once in the total

#### Scenario: Link to an external network
- **GIVEN** a router with one attached device and one link to an external network
- **WHEN** the app asks for its neighbours
- **THEN** only the attached device is listed, with the total 1

#### Scenario: Neighbour was deleted
- **GIVEN** a map that still has a link to a device that is deleted from the inventory
- **WHEN** the app asks for the neighbours
- **THEN** that device is neither listed nor counted

#### Scenario: No Atlas
- **GIVEN** an installation where Atlas is turned off
- **WHEN** the app requests bootstrap
- **THEN** Atlas is reported unavailable and the app hides the entry
