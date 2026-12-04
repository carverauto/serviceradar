# Design

## Toolchain and packaging

Use the immutable OTP 29.1.3 Ubuntu 24.04 archives from Hex for the Linux amd64 Bazel toolchain and the arm64 release payload. Pin the matching Erlang source release for the Darwin toolchain and the OTP 29 prebuilt archive for Elixir 1.20.5. Keep the ServiceRadar application and container CI, lint, and developer toolchains on the same pair. The independently tagged Palisade (`.github/workflows/palisade-publish.yml`) and ServiceRadar UI (`.github/workflows/serviceradar-ui-publish.yml`) Hex package publishing gates intentionally retain their OTP 28.1 compatibility baseline and are excluded from this upgrade. Reuse the existing release rules and published architecture matrix for Core, Web-NG, Agent Gateway, and NVR. [amd64 OTP build index](https://builds.hex.pm/builds/otp/amd64/ubuntu-24.04/builds.txt), [arm64 OTP build index](https://builds.hex.pm/builds/otp/arm64/ubuntu-24.04/builds.txt), [Elixir build index](https://builds.hex.pm/builds/elixir/builds.txt)

## OpenSSL runtime layer

The Ubuntu 24.04 OTP archive uses OpenSSL 3.0. Package the crypto NIF and callback from the matching OTP 29.1.3 Ubuntu 26.04 builds with Debian's OpenSSL 3.5.9 CLI, libraries, and legacy provider. The NIFs and OpenSSL libraries we package require glibc symbols available on Ubuntu 24.04. Keep the Ubuntu 24.04 BEAM executable and OTP applications and load the paired libraries from the release process's search path. The shared Elixir image rule adds this layer to each supported architecture. [Hex build recipe](https://github.com/hexpm/bob/blob/main/priv/scripts/otp/otp-ubuntu-24.04.dockerfile), [Debian OpenSSL source package](https://tracker.debian.org/pkg/openssl)

## Runtime qualification

Run packaged startup and relevant native library checks for the existing release architectures. Record the OTP version and loaded OpenSSL from the candidate containers. Erlang filters TLS groups according to the linked OpenSSL version, so check the negotiated group on the actual NATS TLS connection. Exercise peer verification, reconnect, and JetStream publish/consume against an isolated TLS 1.3 hybrid-only listener with synthetic credentials. Verify compatibility with the standard listener during the canary. [OTP TLS hardening guide](https://www.erlang.org/doc/apps/ssl/ssl_hardening.html)

## Promotion and rollback

Use signed commit images from the verified OCI workflow. Roll the deployed Elixir workloads on the farm canary and check cluster membership across OTP versions during the rollout, then runtime versions, readiness, and NATS connectivity after convergence. Promote the same verified digests through the demo GitOps branch. Record the prior workload image pins and Helm revision for rollback. Prepare the 1.9.1 metadata after demo verification.
