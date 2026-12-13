## 1. Settings
- [x] 1.1 Add the nullable Sysmon selection attribute and its migration.
- [x] 1.2 Keep SNMP selection, polling and rules unchanged for Sysmon edits.
- [x] 1.3 Reject saves when the displayed metric source is stale or missing.

## 2. UI
- [x] 2.1 Use one selection helper for the interface page, device table and favorites.
- [x] 2.2 Carry the displayed source through delayed and bulk saves.
- [x] 2.3 Show, query and edit chart groups only for their own source.

## 3. Verification
- [x] 3.1 Add synthetic tests for both catalog transitions, groups, favorites, delayed saves and the column shape.
- [ ] 3.2 Run the database-backed cases in the shared CI fixture.
