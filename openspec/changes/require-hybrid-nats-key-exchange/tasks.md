## 1. Compatibility

- [x] 1.1 Prepend the AWS-LC `X25519MLKEM768` key-exchange group on the managed Rust NATS connector's ring provider in Cargo and Bazel while preserving ring authentication and certificate policy.
- [x] 1.2 Verify production connector negotiation and existing certificate-policy failures with synthetic peers and with the pinned NATS server image. Cover hybrid preference and classical interoperability.
- [x] 1.3 Add the opt-in Helm client-listener policy and verify that an actual strict NATS server accepts the hybrid client and rejects a classical-only client.
- [ ] 1.4 Run focused checks on the remote build and test path. Submit committed implementation through no-mistakes.

## 2. Farm01

- [ ] 2.1 Verify the full listener client matrix, including reconnect and scoped JetStream delivery, against the canary and staged client builds.
- [ ] 2.2 Enable strict mode on the farm01 shared client listener after all expected clients demonstrate hybrid negotiation. Verify post-rollout ingestion and retain rollback evidence.
