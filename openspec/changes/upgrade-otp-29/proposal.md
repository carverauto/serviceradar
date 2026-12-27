# Change: Upgrade ServiceRadar to Erlang/OTP 29.1.3

## Why

Elixir 1.20.5 supports OTP 27 through 29. ServiceRadar ships OTP 28 in its current Elixir images because the Elixir upgrade kept the existing runtime pins. OTP 29.1.3 gives ServiceRadar a supported production target and makes hybrid key exchange the preferred TLS 1.3 group when the loaded OpenSSL provides it. [Elixir compatibility](https://elixir.hexdocs.pm/compatibility-and-deprecations.html), [OTP 29 release notes](https://www.erlang.org/downloads/29), [#7196](https://github.com/carverauto/serviceradar/issues/7196)

## What changes

- Pair Elixir 1.20.5 with OTP 29.1.3 in the Bazel toolchains, release payloads, and ServiceRadar application/container CI and developer pins.
- Package OpenSSL 3.5 and an ML-KEM-enabled OTP crypto NIF in each Elixir image architecture.
- Qualify release packaging, native library loading, mixed OTP 28/29 BEAM clustering, and peer-verified NATS TLS from the shipped images.
- Roll the verified images to the farm canary, then demo. Prepare ServiceRadar 1.9.1 after both rollouts pass.

## Impact

- Affected specification is `container-image-builds`.
- Affected build inputs include the Bazel module and lockfile, Elixir release packaging, tool versions, and ServiceRadar application/container CI workflows.
- The independently tagged Palisade (`.github/workflows/palisade-publish.yml`) and ServiceRadar UI (`.github/workflows/serviceradar-ui-publish.yml`) Hex package publishing gates were out of scope of this change and kept an OTP 28.1 compatibility baseline. Since #7955 they run on the same Erlang/OTP release as the product (29.2.1).
- NATS strict-mode rollout and ML-DSA certificate qualification retain their separate approval and verification paths.
