## ADDED Requirements

### Requirement: Order-independent mapper interface attribution

A job SHALL resolve an unnamed positive interface index only from the owner
of that index. It SHALL preserve explicit names, prefer exact device identity,
and leave equally strong conflicting names unresolved. Reordering equivalent
interface updates or repeating them SHALL preserve the result.

#### Scenario: Multiple devices share an index
- **GIVEN** several devices have the same index, a link has no explicit local name, and an adapter generated a fallback name for its interface
- **WHEN** an interface-table observation identifies the reporting device and port
- **THEN** publication SHALL use that device's interface name and job identity consistently in the link and its typed observation

#### Scenario: Conflicting names survive retries
- **GIVEN** two equally authoritative names describe one device and index
- **WHEN** either observation is replayed or the job is reconciled
- **THEN** the mapper SHALL retain the index without inferring either name

#### Scenario: Recursive discovery changes an inferred name
- **GIVEN** an initial topology observation includes an inferred local port name
- **WHEN** recursive discovery adds an equally strong conflicting name for the same device and index
- **THEN** the completed job SHALL retain the index and clear the inferred name in the link, typed observation, and serialized observation

### Requirement: Unambiguous recursive identity lookup

The mapper SHALL preserve the existing discovery scope, eligibility and
recursion settings while refusing arbitrary selections from conflicting
identity hints.

#### Scenario: Aliases are not unique
- **GIVEN** two devices share a short name or chassis identifier and report different addresses
- **WHEN** the same set of observations is processed in any order
- **THEN** the conflicting hint SHALL NOT select an address
- **AND** an explicit eligible management address SHALL remain usable
- **AND** repeating an identical observation SHALL NOT introduce ambiguity
