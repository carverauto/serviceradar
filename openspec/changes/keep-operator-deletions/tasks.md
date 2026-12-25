## 1. Permanent operator deletions
- [ ] 1.1 Make `ui_delete` and `bulk_delete` retained reasons and a named operator subset, and check that only operator actions write them
- [ ] 1.2 Withhold, without re-seeding or re-issuing, in `BatchResolver` and `SourceReactivation`; match `agent_id` to an operator-deleted device, only when no live device matches, in `Resolver` and `BatchResolver`; use the shared list in `MapperResultsIngestor`
- [ ] 1.3 Test that sweep, mapper, sync, source reactivation, camera inventory and agent check-in leave an operator-deleted device deleted and create no other device, and that an operator restore still works
- [ ] 1.4 Keep the deletion after the purge: keep `name`, `hostname`, `ip` and `device_identifiers` rows, exclude those identifiers from the daily identifier cleanup, keep sightings and acknowledgements, keep the `platform.ocsf_agents` row and its child rows with `device_uid` on the tombstone, and seed no device for its address
- [ ] 1.5 Update the lifecycle model in `formal/dire` and `docs/docs/dire-identity-model.md`

## 2. Sightings
- [ ] 2.1 Add `platform.deleted_device_sightings` and its Ash resource, with device read permission
- [ ] 2.2 Record a sighting from each path that refuses an operator-deleted device
- [ ] 2.3 Delete a device's sightings on restore

## 3. Operator views
- [ ] 3.1 "Deleted, still seen" view on the Devices page with count, Restore, Add as new device and Keep deleted; Add as new device mints a new uid, bypasses the manual-add restore, and acknowledges the deleted device's sightings
- [ ] 3.2 Count and link on the sweep job page
- [ ] 3.3 Sightings on the deleted device's own page, acknowledged ones included
- [ ] 3.4 `in:deleted_device_sightings` in SRQL, its catalog entry and access rule
- [ ] 3.5 Document deletion, sightings and restore in `docs/docs/network-sweeps.md`

## 4. Validation
- [ ] 4.1 `openspec validate keep-operator-deletions --strict`
- [ ] 4.2 On demo: delete a device that a sweep still reaches; it stays deleted, appears in the view, and Restore brings it back
