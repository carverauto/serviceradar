# Design

## Toolchain and packaging

Use the immutable OTP 29.1.3 Ubuntu 24.04 archives from Hex for the Linux amd64 Bazel toolchain and the arm64 release payload. Pin the matching Erlang source release for the Darwin toolchain and the OTP 29 prebuilt archive for Elixir 1.20.5. The developer and application CI pins in [`.tool-versions`](../../../.tool-versions) select the same OTP-specific Elixir build. See the [proposal scope](proposal.md#impact) for the independently tagged Hex publishing gates. Reuse the existing release rules and published architecture matrix for Core, Web-NG, Agent Gateway, and NVR. [amd64 OTP build index](https://builds.hex.pm/builds/otp/amd64/ubuntu-24.04/builds.txt), [arm64 OTP build index](https://builds.hex.pm/builds/otp/arm64/ubuntu-24.04/builds.txt), [Elixir build index](https://builds.hex.pm/builds/elixir/builds.txt)

## OpenSSL runtime layer

The Ubuntu 24.04 OTP archive uses OpenSSL 3.0. Package the crypto NIF and callback from the matching OTP 29.1.3 Ubuntu 26.04 builds with Debian's OpenSSL 3.5.10 CLI, libraries, and legacy provider. The NIFs and OpenSSL libraries we package require glibc symbols available on Ubuntu 24.04. Keep the Ubuntu 24.04 BEAM executable and OTP applications and load the paired libraries from the release process's search path. The shared Elixir image rule adds this layer to each supported architecture. [Hex build recipe](https://github.com/hexpm/bob/blob/main/priv/scripts/otp/otp-ubuntu-24.04.dockerfile), [Debian OpenSSL source package](https://tracker.debian.org/pkg/openssl)

## Runtime qualification

Run packaged startup and relevant native library checks for the existing release architectures. Record the OTP version and loaded OpenSSL from the candidate containers. Erlang filters TLS groups according to the linked OpenSSL version, so check the negotiated group on the actual NATS TLS connection. Exercise peer verification, reconnect, and JetStream publish/consume against an isolated TLS 1.3 hybrid-only listener with synthetic credentials. Verify compatibility with the standard listener during the canary. [OTP TLS hardening guide](https://www.erlang.org/doc/apps/ssl/ssl_hardening.html)

## Distribution TLS options files

From OTP 29.2.1 (SSL 11.8.1), OTP reads the `-ssl_dist_optfile` file as one literal term and refuses a file that relies on evaluation. The packaged managed configuration and the Helm chart's options file are literal terms that load on OTP 29.2 and 29.2.1 alike. The managed file holds only the fixed TLS policy. The release scripts and the image launcher check the certificate, key, CA, and policy key files before OTP starts, then pass the certificate paths as `-ssl_dist_opt` values. The chart's peer identity check is the `ServiceRadar.Security.DistributionIdentity.verify/3` function, which the file names, and the identities are passed as that function's state. [OTP 29.2.1 SSL notes](https://github.com/erlang/otp/blob/OTP-29.2.1/lib/ssl/doc/notes.md)

## Promotion and rollback

Use signed commit images from the verified OCI workflow. Roll the deployed Elixir workloads on the farm canary and check cluster membership across OTP versions during the rollout, then runtime versions, readiness, and NATS connectivity after convergence. Promote the same verified digests through the demo GitOps branch. Record the prior workload image pins and Helm revision for rollback. Prepare the 1.9.1 metadata after demo verification.
