## ADDED Requirements

### Requirement: Corroborated controller client ownership

The mapper SHALL preserve explicit canonical IDs and registered MAC
ownership for controller client attachments. Where multiple inventory rows claim an
unregistered MAC in the observation partition, controller evidence SHALL
select only a unique device with both the same primary address and MAC.
This selection SHALL NOT merge devices or change primary addresses.

#### Scenario: Two inventory devices report a single unregistered MAC
- **GIVEN** multiple device IDs report the client MAC with different addresses
- **WHEN** the controller reports the MAC together with one matching eligible address
- **THEN** both resolution passes SHALL retain the ID for that pair regardless of row order
- **AND** equivalent spellings of an address SHALL identify or contest the same pair

#### Scenario: A device column lists several MACs
- **GIVEN** one device reports only the client MAC and another lists it after a different MAC
- **WHEN** the controller reports the MAC
- **THEN** both devices SHALL compete for the client in their partition

#### Scenario: An ownership lookup fails
- **WHEN** the registration or inventory lookup for a controller client cannot complete
- **THEN** an explicit ID or a registration that did load SHALL still identify the client
- **AND** any other controller client SHALL remain unresolved and SHALL NOT be promoted

#### Scenario: The MAC is registered in another partition
- **WHEN** one batch contains observations from several partitions
- **THEN** a MAC registered in one partition SHALL NOT supply an identity in another

#### Scenario: The reported pair is ambiguous
- **WHEN** the MAC has multiple claims and no unique eligible pair
- **THEN** the observation SHALL remain unresolved
- **AND** name matching, alias resolution and provisional promotion SHALL NOT supply an identity
