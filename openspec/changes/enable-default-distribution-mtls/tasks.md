# Tasks

- [x] Make Helm distribution mTLS the default while preserving managed
  certificate policy and current CA/PEM issuance.
- [x] Add and verify the one-time Helm migration after the Core-dependent
  pre-upgrade hooks. Cover fresh install, live TCP upgrade, already-encrypted
  upgrade, interrupted retry, and controlled rollback.
- [x] Keep production Compose TLS enabled and reject missing, unreadable, or
  empty required TLS options files in all three packaged release entrypoints.
- [x] Render production Compose and exercise its mounted TLS files with the
  packaged runtimes, verifying mutual TLS and inter-role RPC.
- [x] Document upgrade interruption, supported recovery, and peer checks.
- [ ] Pass OpenSpec, focused Helm and release validation, and no-mistakes review.
