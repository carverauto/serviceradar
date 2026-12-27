# syntax=docker/dockerfile:1
# Base images are pinned by the digest of their multi-arch index. A daily job reports when
# Docker Hub's tag moves; bump the digest then (`crane digest docker.io/library/<image>:<tag>`).
#
# Build stage
# Stable toolchain pinned to rust-toolchain.toml. Do not build on nightly: the RustSec
# ignore for curve25519-dalek 4.x in scripts/ci/rustsec-audit.sh assumes a stable rustc.
# The build stays on bookworm (glibc 2.36): scripts/setup-package.sh packages the binary
# from /output into a .deb, and an older glibc keeps that package installable on more hosts.
FROM rust:1.98.0-bookworm@sha256:82150a52ec202c1b14d7817e14516c392bb7f5cfebd88f1ed531cb37ebd39922 AS builder

# Build from workspace root so path deps resolve
WORKDIR /usr/src/serviceradar

# Install dependencies for building (protoc for tonic-build and OpenSSL headers)
RUN apt-get update && apt-get install -y \
    protobuf-compiler \
    pkg-config \
    libssl-dev \
    ca-certificates \
    && rm -rf /var/lib/apt/lists/*

# Copy the Cargo workspace. Cargo loads every member's manifest before it builds one, so
# all members have to be present, not only the crate this image ships.
COPY Cargo.toml Cargo.lock ./
COPY config ./config
COPY elixir/serviceradar_core/native ./elixir/serviceradar_core/native
COPY elixir/serviceradar_object_storage/native ./elixir/serviceradar_object_storage/native
COPY elixir/serviceradar_srql/native ./elixir/serviceradar_srql/native
COPY elixir/web-ng/native ./elixir/web-ng/native
COPY integration_tests ./integration_tests
COPY js/topology-layout ./js/topology-layout
COPY proto ./proto
COPY rust ./rust
COPY third_party/rust_patches ./third_party/rust_patches

# Build for native architecture (no cross-compilation)
RUN --mount=type=cache,id=cargo-registry,target=/usr/local/cargo/registry \
    --mount=type=cache,id=cargo-git,target=/usr/local/cargo/git \
    --mount=type=cache,id=cargo-target-flow-collector,target=/tmp/cargo-target \
    CARGO_TARGET_DIR=/tmp/cargo-target cargo build \
        -p serviceradar-flow-collector \
        --locked \
        --release && \
    mkdir -p /usr/src/serviceradar/target/release && \
    cp /tmp/cargo-target/release/serviceradar-flow-collector /usr/src/serviceradar/target/release/serviceradar-flow-collector

# Runtime stage
FROM debian:trixie-slim@sha256:8aa5a7bf5a1955bddbe7d74fcdd0b91ab30e74362a8b73af672b0481b35b44a0

RUN apt-get update && apt-get install -y \
    libssl-dev \
    ca-certificates \
    procps \
    && rm -rf /var/lib/apt/lists/*

# Create directories
RUN mkdir -p /output /var/lib/serviceradar /var/log/serviceradar

# Copy the binary from the builder stage
COPY --from=builder /usr/src/serviceradar/target/release/serviceradar-flow-collector /usr/local/bin/serviceradar-flow-collector
COPY --from=builder /usr/src/serviceradar/target/release/serviceradar-flow-collector /output/serviceradar-flow-collector

# Configuration and user setup
WORKDIR /etc/serviceradar
COPY rust/flow-collector/flow-collector.json /etc/serviceradar/flow-collector.json

# Non-root user, uid/gid 10001 as in the Bazel-built images
RUN groupadd -r -g 10001 serviceradar && useradd -r -u 10001 -g serviceradar serviceradar && \
    chown -R 10001:10001 /etc/serviceradar /var/lib/serviceradar /var/log/serviceradar

USER 10001:10001

# Expose sFlow (6343), NetFlow (2055), and metrics (50048) ports
EXPOSE 6343/udp 2055/udp 50048/tcp

ENTRYPOINT ["/usr/local/bin/serviceradar-flow-collector"]
CMD ["--config", "/etc/serviceradar/flow-collector.json"]
