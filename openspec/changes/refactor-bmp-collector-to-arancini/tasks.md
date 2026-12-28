## 1. Dependency and Runtime Strategy
- [x] 1.1 Update `rust/bmp-collector` to consume `arancini-lib` as an external dependency (crate release or pinned git revision).
- [x] 1.2 Receive BMP over TCP with a bounded decoder and a deadline for each frame.
- [x] 1.3 Document the external dependency and the coordinated rollout.

## 2. Binary Publish Contract
- [x] 2.1 Use one `ARANCINI_CAUSAL` stream for routes, peers and routers.
- [x] 2.2 Keep optional fields, routing correlation, source time and replay identity.
- [x] 2.3 Exercise both route directions, the peer transitions and router lifecycle.

## 3. Performance and Reliability
- [x] 3.1 Add backpressure and publish-ack timeout handling for burst BMP input.
- [ ] 3.2 Add benchmark/fixture validation for sustained BMP bursts and publish latency telemetry.
- [ ] 3.3 Verify reconnect/retry behavior for transient NATS failures without message-contract corruption.

## 4. Deployment Wiring
- [x] 4.1 Add Docker Compose service wiring/config for BMP collector consistent with other external collectors.
- [x] 4.2 Add image/build target wiring for BMP collector in the existing packaging pipeline.
- [ ] 4.3 Document local/dev and demo runbook steps for enabling BMP ingest.

## 5. Validation
- [x] 5.1 Run collector unit/integration tests for BMP decode + publish contract.
- [x] 5.2 Verify the Rust writer, Core state projectors and removal of JSON consumers.
- [x] 5.3 Run `openspec validate refactor-bmp-collector-to-arancini --strict`.
