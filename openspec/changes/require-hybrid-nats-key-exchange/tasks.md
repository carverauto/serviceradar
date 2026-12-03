## 1. Compatibility

- [x] 1.1 Prepend the AWS-LC `X25519MLKEM768` key-exchange group on the managed Rust NATS connector's ring provider in Cargo and Bazel while preserving ring authentication and certificate policy.
- [x] 1.2 Verify production connector negotiation and existing certificate-policy failures with synthetic peers and with the pinned NATS server image. Cover hybrid preference and classical interoperability.
- [x] 1.3 Add the opt-in Helm client-listener policy and verify that an actual strict NATS server accepts the hybrid client and rejects a classical-only client.
- [x] 1.4 Run the three focused checks on BuildBuddy (invocation `fb215122-b1a2-4936-a4a5-b0de1fe075e2`).
- [x] 1.5 Submit the committed implementation through no-mistakes.

## 2. Farm01

- [x] 2.1 Verify the hybrid and classical controls, reconnect, and scoped JetStream delivery on the isolated canary.
- [ ] 2.2 Complete the full listener client matrix with the staged client builds. The deployed BEAM runtime does not offer the hybrid group.
- [ ] 2.3 Enable strict mode on the farm01 shared client listener after all expected clients demonstrate hybrid negotiation. Verify post-rollout ingestion and retain rollback evidence.
