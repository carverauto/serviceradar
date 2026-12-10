## ADDED Requirements

### Requirement: First-party service images use non-root distroless or scratch runtimes
First-party ServiceRadar service images SHALL build on shell-free `scratch` or Debian 13 distroless base profiles (`distroless_static` or `distroless_cc`) running as a numeric non-root user (`10001`), except for explicitly documented shell-capable operator or infrastructure images.

#### Scenario: Building a migrated service image without a shell
- **GIVEN** a first-party service image is migrated to `scratch`, `distroless_static`, or `distroless_cc`
- **WHEN** its multi-arch OCI image index is built for `linux/amd64` and `linux/arm64`
- **THEN** the image layers SHALL NOT contain `/bin/sh`, `/bin/bash`, `/bin/ash`, `/bin/dash`, `/bin/busybox`, `/usr/bin/sh`, `/usr/bin/bash`, `/usr/bin/ash`, `/usr/bin/dash`, or `/usr/bin/busybox`
- **AND** the image OCI config SHALL specify a numeric non-root `User` (`10001`)

#### Scenario: Operator toolbox remains an explicit shell-capable exception
- **GIVEN** `serviceradar-tools` provides interactive operator diagnostics requiring a shell and CLI utilities
- **WHEN** the container image build policy is evaluated
- **THEN** `serviceradar-tools` SHALL remain on the explicit shell-capable allowlist alongside documented infrastructure exceptions (`serviceradar-cnpg`, `arc-runner`)

### Requirement: Distroless contract is enforced by automated OCI inspection tests
The repository SHALL enforce non-root and shell-absence invariants on multi-arch service image indexes through an automated Bazel contract test.

#### Scenario: Failing CI when a shell binary enters a distroless image
- **GIVEN** a multi-arch service image index is not on the explicit shell-capable allowlist
- **WHEN** `//docker/images:distroless_contract_test` runs against the built OCI image index
- **THEN** the test SHALL fail if any platform manifest contains a forbidden shell binary or runs as root (`0` or empty `User`)
