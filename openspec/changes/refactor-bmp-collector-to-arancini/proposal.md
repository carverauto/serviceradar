# Change: Send native Arancini records to the Rust telemetry writer

## Why

The collector accepts BMP over TCP. Encoding decoded updates as JSON forces
the writer to rebuild each route and can lose optional attributes or source
time. The Rust writer can read the same binary update as the standalone
Arancini project. Peer and router transitions need a typed handoff to Core.

## What Changes

- Keep `arancini-lib` as an external, revision-pinned dependency.
- Send unpacked Cap'n Proto updates and protobuf peer and router events
  through the three subject families of `ARANCINI_CAUSAL`.
- Use the Rust writer for telemetry and forward typed state inputs to Core.
- Remove the retired JSON consumer and the Elixir BMP storage path. This
  is a breaking wire change. Upgrade the collector, writer and Core together.
- Keep the collector's admission limits, backpressure and JetStream acks.

## Impact

The `observability-signals` and `docker-compose-stack` specifications cover
the binary formats and the deployment. Cargo, Bazel, the BMP collector,
the writer, the shared schema, Core's state projectors and the JetStream
consumer inventory change together. No telemetry table changes are needed.
