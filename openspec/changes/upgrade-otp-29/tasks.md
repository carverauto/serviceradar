# Tasks

- [x] 1. Pin OTP 29.1.3 and the matching Elixir 1.20.5 build across Bazel toolchains, release payloads, and ServiceRadar application/container CI and developer setup (excluding the independently tagged Palisade and ServiceRadar UI Hex package publishing gates, which retain OTP 28.1).
- [x] 2. Package OpenSSL 3.5 and the matching OTP crypto NIFs in the Elixir images.
- [ ] 3. Run remote unit, integration, quality, and release packaging checks with compiler warnings fatal.
- [ ] 4. Publish signed commit images. Verify boot, native library loading, and the runtime and OpenSSL versions for supported release architectures. Verify NATS TLS negotiation and reconnect with a JetStream round trip.
- [ ] 5. Roll farm01 and verify mixed-runtime BEAM connectivity during the roll and workload health after it.
- [ ] 6. Promote the same digests to demo and verify automatic Argo sync and workload health.
- [ ] 7. Prepare the 1.9.1 metadata and validate the release dry run.
