# Change: Require hybrid key exchange on a verified NATS client listener

## Why

The broker and managed Rust NATS connections already support hybrid key exchange. The direct PEM connections used by the deployed collectors still offer only classical groups. Requiring hybrid key exchange after a compatibility rollout protects retained NATS traffic against a future break of classical key exchange.

## What changes

- Make the managed Rust NATS path prefer TLS 1.3 `X25519MLKEM768` using the existing AWS-LC build integration. Preserve current certificate and peer-policy checks.
- Give flow-collector, log-collector, and trapd the same preference on direct NATS connections that use deployment-provided PEM credentials, including the log collector's rules watcher. Preserve the existing TLS requirements, certificate checks, and PEM reload on reconnect.
- Add an opt-in strict mode for the chart's NATS client listener. Strict mode accepts TLS 1.3 with `X25519MLKEM768` only. Deployments retain existing compatibility until they enable strict mode.
- Prove actual client compatibility on a scoped farm01 canary before enabling strict mode on its shared listener.

## Impact

- New capability: `nats-transport-security`.
- Affected code: Rust NATS connection options, collector connection and reconnect tests, and the Helm NATS client listener.
- Phase two covers externally issued PEM ML-DSA mTLS without an OpenBao dependency in a separate proposal. [#7196](https://github.com/carverauto/serviceradar/issues/7196)
