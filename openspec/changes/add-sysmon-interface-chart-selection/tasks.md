## 1. Settings
- [x] 1.1 Add the nullable Sysmon selection attribute and its migration.
- [x] 1.2 Keep SNMP selection, polling and rules unchanged for Sysmon edits.
- [x] 1.3 Reject saves when the displayed metric source is stale or missing.
- [x] 1.4 Sync generated rules and polling only when the stored SNMP settings change.
- [x] 1.5 Keep the other source's stored groups when a page saves its own.
- [x] 1.6 Keep SNMP target credentials out of interface selection sync.
- [x] 1.7 Request one config refresh for a batch of interface saves.
- [x] 1.8 Reject saves whose polling or rule writes fail, and edits made before settings load.
- [x] 1.9 Reject ambiguous targets and lost catalogs, and keep tuned OIDs.
- [x] 1.10 Move upgraded counters to their new OID, and sync from the checked interface.
- [x] 1.11 Reject OIDs owned by custom counters, and keep existing target names.
- [x] 1.12 Keep configured packet counters when the compiler derives missing ones.
- [x] 1.13 Keep polling targets that lose their last OID, and read JSON string catalogs.
- [x] 1.14 Match both numeric OID spellings and compile the one the agent accepts.
- [x] 1.15 Leave targets without an OID out of the target limit.
- [x] 1.16 Refuse conflicting definitions of one OID and collapse equivalent ones.
- [x] 1.17 Evaluate thresholds on the 32-bit or 64-bit counter that has samples.
- [x] 1.18 Enable the counters discovery offers, reject new selections that cannot be polled, and treat an interface without settings as off.
- [x] 1.19 Sync polling and rules for every settings action, from the interface the selection was checked against.
- [x] 1.20 Disable the rules of removed thresholds and alerts, and reject a changed selection that would leave nothing polled.
- [x] 1.21 Sync only the rules of metrics a save changes, and reconcile polling whenever any action submits the selection again.
- [x] 1.22 Keep the stored SNMP field an upsert omits, and reject Sysmon counters added to the SNMP selection.
- [x] 1.23 Resolve requested defaults from discovery whatever is stored, and reject added Sysmon counters while collection is off.
- [x] 1.24 Keep a Sysmon counter stored in the SNMP selection when a page enables or edits SNMP counters.
- [x] 1.25 Store and read a repeated Sysmon counter once.

## 2. UI
- [x] 2.1 Use one selection helper for the interface page, device table and favorites.
- [x] 2.2 Carry the displayed source through delayed and bulk saves.
- [x] 2.3 Show, query and edit chart groups only for their own source.
- [x] 2.4 Draw thresholds on 64-bit series everywhere, and reject device table metric changes while settings are unread.
- [x] 2.5 Mark profiles whose OID templates conflict.
- [x] 2.6 Keep hidden counters hidden on group edits, and honor disabled thresholds everywhere.
- [x] 2.7 Keep undiscovered group members on edit, and draw no percentage line without a speed.
- [x] 2.8 Keep the threshold type while the speed is unknown, and chart errors apart from packets.
- [x] 2.9 Limit percentage thresholds to octet counters and label absolute values with their unit.
- [x] 2.10 Apply each page edit to the current settings, and reject edits to a changed group.
- [x] 2.11 Show discovery guidance instead of collection controls for ports without discovered counters.
- [x] 2.12 Reject stale threshold saves for a deselected counter and groups without members.
- [x] 2.13 Reject a threshold form whose stored threshold changed, and show the current values.
- [x] 2.14 Write only the changed fields of a threshold form, and describe what enabling favorites collects.
- [x] 2.15 Save nothing for an unchanged threshold form, and use one event severity in the form, charts and events.
- [x] 2.16 Show a threshold as active only while the evaluator checks it.
- [x] 2.17 Skip a threshold whose comparison has an unsupported type without stopping the others.
- [x] 2.18 Schedule the evaluator on every save by the same rule it evaluates thresholds with.

## 3. Verification
- [x] 3.1 Add synthetic tests for both catalog transitions, groups, favorites, delayed saves and the column shape.
- [ ] 3.2 Run the database-backed cases in the shared CI fixture.
