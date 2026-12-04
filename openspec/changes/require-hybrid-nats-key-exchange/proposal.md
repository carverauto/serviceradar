# Change: Require hybrid key exchange on a verified NATS client listener

## Why

Before this change, the broker and managed Rust NATS connections already supported hybrid key exchange, while the affected direct PEM collector connections offered only classical groups. Requiring hybrid key exchange after a compatibility rollout protects retained NATS traffic against a future break of classical key exchange.

## What changes

- Make the managed Rust NATS path prefer TLS 1.3 `X25519MLKEM768` using the existing AWS-LC build integration. Preserve current certificate and peer-policy checks.
- Extend the hybrid preference to the [direct Rust collector connections](specs/nats-transport-security/spec.md#requirement-direct-rust-collector-tls-connections-prefer-hybrid-key-exchange).
- Add an opt-in strict mode for the chart's NATS client listener. Strict mode accepts TLS 1.3 with `X25519MLKEM768` only. Deployments retain existing compatibility until they enable strict mode.
- Prove actual client compatibility on a scoped farm01 canary before enabling strict mode on its shared listener.

## Impact

- New capability: `nats-transport-security`.
- Affected code: Rust NATS connection options, direct collector TLS and process tests, and the Helm NATS client listener.
- Phase two covers externally issued PEM ML-DSA mTLS without an OpenBao dependency in a separate proposal. [#7196](https://github.com/carverauto/serviceradar/issues/7196)
