## ADDED Requirements
### Requirement: Agent-Reported Interface Charts
The interface details page SHALL offer Sysmon byte and total packet charts for a port with a positive interface index that an agent reported and that has no SNMP metric catalog. A port with a catalog SHALL keep the SNMP collection and threshold controls.

#### Scenario: Agent-reported port without a catalog
- **GIVEN** an indexed port reported by host inventory or Sysmon with no SNMP metric catalog
- **WHEN** an operator opens its details page
- **THEN** the page offers received and sent byte and packet counters
- **AND** queries only samples for that device and interface index

#### Scenario: Catalog stored as JSON strings
- **GIVEN** an indexed port reported by an agent whose SNMP metric catalog holds JSON-encoded entries
- **WHEN** an operator opens its details page
- **THEN** the page shows SNMP collection with every metric in the catalog

#### Scenario: Ordinary port without a catalog
- **GIVEN** a port that no agent reported and that has no SNMP metric catalog
- **WHEN** an operator opens its details page
- **THEN** the page offers discovery guidance

#### Scenario: Device table port without discovered counters
- **GIVEN** a device table row that has no SNMP metric catalog or was inferred from SNMP samples, and that no agent reported
- **WHEN** an operator views it, or selects it for a bulk metrics change
- **THEN** the row shows discovery guidance instead of an enable control, and a bulk enable skips it
- **AND** its charts, favorite, tags and Internet egress controls keep working
- **AND** collection that is already on can still be turned off for a port in inventory
- **AND** a bulk disable skips a row without a catalog whose collection is off

#### Scenario: Edit from an older page
- **GIVEN** two open pages of one interface
- **WHEN** one page saves a counter, threshold or group and the older page then saves a different one
- **THEN** both changes are stored
- **AND** an edit to a group that the other page changed or deleted is rejected
- **AND** a threshold save is rejected when the other page selected, deselected or changed the threshold of that counter under either IF-MIB name
- **AND** the form then shows the current values, so a second save is based on them

#### Scenario: Source changes after the page is shown
- **GIVEN** an operator changes a chart or collection choice on a displayed port
- **WHEN** the port gains or loses its catalog, or is no longer listed, before the choice is saved
- **THEN** the save is rejected
- **AND** SNMP polling targets are unchanged

#### Scenario: Settings cannot be read
- **GIVEN** a details page whose stored interface settings failed to load
- **WHEN** an operator edits metrics, thresholds, groups, the favorite or Internet egress
- **THEN** the edit is rejected and the stored settings are unchanged
- **AND** edits work again after the settings load

#### Scenario: Device table settings cannot be read
- **GIVEN** a device table whose interface settings failed to load, at first or after a save
- **WHEN** an operator toggles metrics, edits them in bulk or enables them for favorites
- **THEN** metrics are shown as unavailable and the change is rejected
- **AND** changes work again after the settings load

#### Scenario: Threshold on a counter charted in 64 bits
- **GIVEN** an enabled threshold on a received or sent octet counter whose rates come from the 64-bit counter
- **WHEN** the interface is charted on its details page, in the device view or as a favorite
- **THEN** the threshold line is drawn on the 64-bit series

#### Scenario: Threshold turned off
- **GIVEN** a configured threshold with generated rules
- **WHEN** an operator clears its event setting and saves
- **THEN** its line is removed and its event and alert rules are disabled
- **AND** its other values are kept

#### Scenario: Threshold on a counter that is not evaluated
- **GIVEN** a stored threshold whose own counter is deselected, or that cannot be evaluated
- **WHEN** the interface is charted alone or in a group, in the device view or as a favorite
- **THEN** no threshold line is drawn and its event and alert badges are off
- **AND** its settings, its chart history and its group membership are kept and can still be edited
- **AND** selecting the counter again shows its threshold as active

#### Scenario: Threshold form saved without a change
- **GIVEN** a stored threshold that omits some fields or holds fields the form does not show
- **WHEN** an operator saves its form
- **THEN** only the fields the operator changed are written
- **AND** saving an unchanged form leaves the threshold and its rules as they were, including an alert disabled separately
- **AND** a counter that was deselected stays off until the threshold itself is edited

#### Scenario: Threshold with a numeric event severity
- **GIVEN** a stored threshold whose event settings hold a numeric severity override
- **WHEN** it is shown in the form, drawn on a chart or raises an event
- **THEN** all of them use the overriding severity
- **AND** only choosing another event severity in the form removes the override

#### Scenario: Percentage threshold without a link speed
- **GIVEN** a percentage threshold on an interface that reports no speed
- **WHEN** the interface is charted or evaluated
- **THEN** no threshold line is drawn and no event is created

#### Scenario: Threshold edited without a link speed
- **GIVEN** a stored percentage threshold on an interface that reports no speed
- **WHEN** an operator changes its other settings and saves
- **THEN** it stays a percentage unless the operator selects the absolute type

#### Scenario: Percentage threshold on a counter that is not octets
- **GIVEN** a packet, discard or error counter
- **WHEN** an operator configures its threshold
- **THEN** only an absolute value in the counter's own unit can be selected or saved
- **AND** a percentage stored earlier is kept, flagged and not evaluated until the operator selects the absolute type

### Requirement: Chart Groups Belong To One Metric Source
The web UI SHALL assign a chart group to Sysmon only when every member is an exact Sysmon interface counter, and to SNMP otherwise. It SHALL show, query, edit and delete a group only on the page of its own source.

#### Scenario: SNMP octet group after the catalog is lost
- **GIVEN** a saved group of SNMP octet counters
- **WHEN** the port loses its catalog and shows Sysmon charts
- **THEN** the group is not shown or editable there
- **AND** it is available again when the catalog returns

#### Scenario: Editing a group with a hidden counter
- **GIVEN** a Sysmon chart group whose stored members include a hidden counter
- **WHEN** an operator renames the group or adds another counter
- **THEN** the hidden counter stays in the group and stays hidden
- **AND** only an added counter is shown

#### Scenario: Editing a group while discovery is incomplete
- **GIVEN** a chart group with a member that the current catalog does not list
- **WHEN** an operator edits the group
- **THEN** that member is listed and kept unless the operator unchecks it

#### Scenario: Group without members
- **GIVEN** a new or stored chart group
- **WHEN** an operator saves it with no counter checked
- **THEN** the save is rejected and the stored groups are unchanged

#### Scenario: Group with mixed SNMP units
- **GIVEN** a chart group with octet, packet, discard and error counters
- **WHEN** the group is charted
- **THEN** octets, packets with discards, and errors are drawn on separate charts
