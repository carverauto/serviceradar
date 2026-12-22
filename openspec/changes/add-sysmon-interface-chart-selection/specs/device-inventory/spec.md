## ADDED Requirements
### Requirement: Sysmon Interface Chart Selection
The system SHALL store the Sysmon chart selection for an interface separately from its SNMP metric selection. The selection SHALL accept only the received and sent byte and packet counters reported by Sysmon.

#### Scenario: Selection is unset
- **GIVEN** interface settings with no Sysmon selection
- **WHEN** the interface shows Sysmon charts
- **THEN** it inherits the stored enabled flag and the byte counters that match the stored selection

#### Scenario: Counter submitted more than once
- **GIVEN** a Sysmon selection that repeats a counter
- **WHEN** it is saved or read
- **THEN** the counter counts once, in its first position

#### Scenario: Charts are explicitly off
- **GIVEN** interface settings with an empty Sysmon selection
- **WHEN** the interface shows Sysmon charts after a reload
- **THEN** no counter is selected
- **AND** the stored SNMP selection does not re-enable them

#### Scenario: Agent chart edit on a polled interface
- **GIVEN** an interface with an SNMP selection, an enabled threshold and a polling target
- **WHEN** an operator changes or hides its Sysmon charts
- **THEN** the SNMP selection, enabled flag, thresholds, rules and polling target are unchanged
- **AND** only chart groups owned by Sysmon are cleared when the charts are hidden

#### Scenario: Generated alert disabled separately
- **GIVEN** an operator disabled the alert rule generated from an enabled interface threshold
- **WHEN** a Sysmon chart selection, a chart group or a favorite changes
- **THEN** the alert rule stays disabled

#### Scenario: SNMP settings saved without a change
- **GIVEN** an enabled SNMP selection with a threshold whose generated alert rule an operator disabled
- **WHEN** the same metrics, in any order, or the same thresholds are saved again
- **THEN** the alert rule stays disabled
- **AND** the polling OIDs are unchanged

#### Scenario: Polling or rule write fails
- **GIVEN** a changed SNMP selection or threshold
- **WHEN** reading or writing its polling target, OIDs or generated rules fails
- **THEN** the save is rejected and the stored settings, OIDs and rules are unchanged
- **AND** the same save succeeds after recovery

#### Scenario: Selection saved before a credential exists
- **GIVEN** a device with an SNMP selection but no SNMP credential
- **WHEN** a credential is added and the same selection is saved again
- **THEN** the interface is polled

#### Scenario: Counter discovered after the selection was saved
- **GIVEN** a selection whose catalog named only some of its counters
- **WHEN** discovery adds the others and the same selection is saved again
- **THEN** the missing OIDs are added
- **AND** the OIDs already configured keep their tuning

#### Scenario: Counter upgraded to 64 bits
- **GIVEN** a polled octet or packet counter whose catalog now names its 64-bit OID
- **WHEN** the same or a changed selection that includes it is saved
- **THEN** the interface polls only the 64-bit OID for that counter
- **AND** the counter keeps its tuning and its alert

#### Scenario: OID already polled by a custom counter
- **GIVEN** an SNMP target with a custom counter on an OID that a selected metric resolves to
- **WHEN** the same or a changed selection that includes the metric is saved
- **THEN** the save is rejected with the OID, the counter and the target named
- **AND** the counters, tuning, alerts and target name are unchanged
- **AND** turning collection off succeeds and keeps the custom counter

#### Scenario: OID without its leading dot
- **GIVEN** a catalog or a configured counter whose numeric OID has no leading dot
- **WHEN** a selection is saved and the SNMP config of its target is compiled
- **THEN** both spellings match the same counter for ownership, removal and packet derivation
- **AND** the config has each OID once, with its leading dot

#### Scenario: Octet and packet counters of different widths
- **GIVEN** a polled port whose octet and packet counters have different widths
- **WHEN** the SNMP config of its target is compiled
- **THEN** each counter name appears once, with its configured OID
- **AND** a packet counter is derived only when no configured OID has its name or OID

#### Scenario: Existing target with a custom name
- **GIVEN** an SNMP target whose name contains spaces
- **WHEN** an interface selection polled through it changes
- **THEN** the target keeps its name

#### Scenario: Conflicting definitions of one OID
- **GIVEN** an SNMP target that stores one OID with and without its leading dot, with different settings
- **WHEN** an operator selects interface metrics polled through it, or its profile is compiled
- **THEN** the save is rejected, the target is not polled, and both definitions stay unchanged
- **AND** this also holds when discovery no longer offers any of the selected metrics
- **AND** turning collection off still succeeds
- **AND** the profile's other targets are still compiled

#### Scenario: Conflicting OID templates
- **GIVEN** a profile whose OID templates define one OID with different names or settings
- **WHEN** the profile is compiled
- **THEN** the devices its query selects are not polled through it and the conflict is reported
- **AND** definitions that agree are polled once

#### Scenario: Swapping targets at the target limit
- **GIVEN** a profile at its target limit
- **WHEN** one explicit target loses its last OID and another gains its first
- **THEN** both targets are kept and the profile still compiles at its limit

#### Scenario: Catalog lost while collection is turned off
- **GIVEN** a save that turns SNMP collection off and has passed its source check
- **WHEN** discovery removes the port or its catalog before the save finishes
- **THEN** the save succeeds and the interface's polling OIDs are removed

#### Scenario: Catalog lost before a selection is saved
- **GIVEN** a polled port whose SNMP metric catalog is now empty
- **WHEN** an operator saves a different, non-empty selection from a page shown earlier
- **THEN** the save is rejected and the polling OIDs are unchanged
- **AND** turning collection off still succeeds

#### Scenario: First selection on a port without octet counters
- **GIVEN** a port whose catalog offers only error counters and that has no stored selection
- **WHEN** collection is enabled from its row, for favorites, in bulk or through the API without naming counters
- **THEN** the offered counters are selected

#### Scenario: Only one SNMP field submitted
- **GIVEN** a stored, enabled selection of error counters on a port that also offers octet counters
- **WHEN** a caller submits only the enabled flag, or only the same counters, through any settings action
- **THEN** the selection, polling OIDs and rules are unchanged
- **AND** submitting collection on with an empty selection selects the defaults discovery offers now, even when older defaults are stored

#### Scenario: Sysmon counter submitted as an SNMP metric
- **GIVEN** any interface and an SNMP selection that does not hold a given Sysmon counter
- **WHEN** a caller adds that counter to the SNMP selection through any settings action, with collection on or off
- **THEN** the save is rejected and the stored settings, chart groups, polling OIDs and rules are unchanged
- **AND** a Sysmon counter already stored in the SNMP selection can still be saved unchanged

#### Scenario: SNMP enabled or edited beside a stored Sysmon counter
- **GIVEN** an SNMP selection that also holds a Sysmon counter, and no separate Sysmon selection
- **WHEN** an operator enables SNMP from the device table, toggles one SNMP counter or saves a threshold
- **THEN** the Sysmon counter stays stored while any SNMP counter is selected
- **AND** its chart is selected if the interface later loses its SNMP catalog

#### Scenario: New selection that cannot be polled
- **GIVEN** an SNMP port whose catalog offers none of the counters in a new selection
- **WHEN** any caller saves that selection
- **THEN** the save is rejected and the stored settings, rules and polling OIDs are unchanged
- **AND** a stored selection that discovery no longer fully offers can still be saved unchanged

#### Scenario: Last pollable counter deselected
- **GIVEN** a stored selection of which discovery now offers only one counter
- **WHEN** a caller deselects that counter and leaves the others selected
- **THEN** the save is rejected and the polling OIDs are unchanged
- **AND** it is accepted when the interface's own target still polls one of the others

#### Scenario: Threshold or alert removed
- **GIVEN** a threshold with generated event and alert rules
- **WHEN** a caller removes the threshold, or only its alert
- **THEN** the rules generated for what was removed are disabled
- **AND** the rules of other counters and interfaces are unchanged, including ones an operator disabled

#### Scenario: Catalog replaced while a selection is saved
- **GIVEN** a new selection that the discovered catalog offers
- **WHEN** discovery replaces that catalog before the save finishes
- **THEN** the selected counters are polled at the OIDs of the catalog they were checked against

#### Scenario: Settings changed through the API
- **GIVEN** a port with a polled counter and generated threshold rules
- **WHEN** a caller turns its collection off or on, or changes its thresholds, through any settings action
- **THEN** its polling OIDs and rules follow the change as they do for a page save
- **AND** submitting the stored selection again adds or upgrades the OIDs discovery offers since

#### Scenario: Turning off collection that was never on
- **GIVEN** a port without stored settings and an independently configured counter named for it
- **WHEN** its collection is turned off
- **THEN** the counter is kept

#### Scenario: Two targets at one host
- **GIVEN** a profile with two SNMP targets at the interface's host
- **WHEN** an operator saves an SNMP selection for that interface
- **THEN** the save is rejected and neither target changes

#### Scenario: Alert window that is not a whole number of minutes
- **GIVEN** a threshold with a 90 second alert window
- **WHEN** the threshold is saved
- **THEN** an alert rule with a 90 second window is created
- **AND** a window that cannot make a valid rule rejects the save

#### Scenario: Batch of interface saves
- **GIVEN** several interfaces whose SNMP selections change in one bulk action
- **WHEN** the saved rows change polling targets and OIDs
- **THEN** one SNMP config refresh is requested for every affected collector
- **AND** a row whose stored settings cannot be read is rejected without changing the other rows

#### Scenario: Chart group save from a stale page
- **GIVEN** a page that loaded before the other metric source saved a chart group
- **WHEN** the page saves or deletes a group of its own source
- **THEN** the stored groups of the other source are kept

### Requirement: Interface Selections Do Not Own SNMP Credentials
An interface metric selection SHALL change only the interface OIDs of an existing SNMP target. It SHALL NOT change or remove that target's version, inline credentials or reusable credential. A target generated for a selection SHALL store no credential and SHALL be polled with the credential resolved at compile time.

#### Scenario: Existing explicit target
- **GIVEN** an explicit SNMP target with its own credential on a profile that has a different one
- **WHEN** an operator changes or clears the metrics selected for an interface at that host
- **THEN** the target keeps its version and credential

#### Scenario: Target loses its last OID
- **GIVEN** an SNMP target with a custom name and port that uses its profile's credential
- **WHEN** an operator turns off the only metric polled through it
- **THEN** the target is kept and left out of the compiled SNMP config
- **AND** selecting the metric again polls it through the same target

#### Scenario: First selection on a profile-backed device
- **GIVEN** a device whose SNMP credential comes from a profile and that has no explicit target
- **WHEN** an operator selects interface metrics
- **THEN** a target without stored credentials is created
- **AND** it is polled with the profile credential

### Requirement: Interface Threshold Counter Names
Interface threshold evaluation SHALL read a counter stored under either its 32-bit or its 64-bit IF-MIB name, preferring the 64-bit rate, in both telemetry backends. It SHALL compute each rate within one producer's SNMP series and SHALL keep the configured name on events and rules.

#### Scenario: Only the 64-bit counter is collected
- **GIVEN** an enabled threshold configured on a 32-bit counter name
- **WHEN** only the 64-bit counter has samples and its rate breaches the threshold
- **THEN** an event is created under the configured name
