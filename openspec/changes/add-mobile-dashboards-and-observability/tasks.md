## 1. Server
- [ ] 1.1 Alert acknowledge, snooze, unsnooze and resolve under `/api/mobile/v1/alerts`; the routes in the `mobile` allowlist.
- [ ] 1.2 Record SRQL gaps found while building each screen; fix them in `rust/srql`.

## 2. Dashboards (both platforms)
- [ ] 2.1 Folder browser, breadcrumbs, search with paths, favourites, recents.
- [ ] 2.2 Panel renderers for all eleven types, with loading, empty and error states.
- [ ] 2.3 Variables and templates; time range; phone and tablet layouts.
- [ ] 2.4 Package dashboards listed and opened in the browser.
- [ ] 2.5 Home screen.

## 3. Devices and observability (both platforms)
- [ ] 3.1 Device list, filters and detail.
- [ ] 3.2 Logs, events, traces, metrics, flows; feature-unavailable states.
- [ ] 3.3 SRQL editor with completion from `/api/srql/catalog`; saved queries on the device.
- [ ] 3.4 Alert list, detail and actions.

## 4. Tests
- [ ] 4.1 Decode every contract fixture; screenshot tests for each panel type, light, dark and large text.
- [ ] 4.2 Property tests: paging never drops or repeats a row over arbitrary page boundaries; filter chips and query text round-trip.
- [ ] 4.3 Fuzz SRQL result decoding.
- [ ] 4.4 Scale check: a folder with 1,000 children and a 10,000-row result scroll smoothly with bounded memory.
