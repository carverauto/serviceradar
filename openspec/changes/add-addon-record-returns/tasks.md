# Tasks: record returns and consumer identities for native add-ons

## 1. Protocol and SDKs
- [ ] 1.1 `addon.proto`: `StreamRecordReturns` with `RecordReturnFrame` and `RecordReturnAck`
- [ ] 1.2 Go SDK (`go/pkg/addon`) and Rust add-on SDK helpers for `record-return:v1`; reference add-on tests

## 2. Agent
- [ ] 2.1 Return pump: receives control-channel returns, delivers over `StreamRecordReturns`, confirms delivery to core only after the add-on acks
- [ ] 2.2 Per-instance bound and back-pressure, isolated from the record relay and digest feed pumps

## 3. Core and Helm
- [ ] 3.1 Core-owned `ADDON_RETURNS` stream; sizing in the render-time budget
- [ ] 3.2 Return router: validates addressing headers and payload size, routes to the addressed agent, acks after confirmed delivery
- [x] 3.3 `addonRecords.consumers[].identity` renders a static NATS user; `returns: true` renders the publish grant; extend `nats_static_user_permissions_test`

## 4. Validation
- [ ] 4.1 Tests: addressed delivery, refusal of unaddressed and oversized returns, offline agent catch-up, duplicate `return_id` after restart, a stalled return consumer not delaying records or digests, default chart grants no external identity return publish
- [ ] 4.2 `openspec validate add-addon-record-returns --strict`
