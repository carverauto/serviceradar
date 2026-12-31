## MODIFIED Requirements

### Requirement: Non-Helm installs ship explicit profile sizes that fit
Docker Compose SHALL ship one preset file per sizing profile that sets `max_file_store` and every stream size explicitly, and packaged or native add-on installs SHALL carry explicit finite sizes; the NATS server configuration SHALL read `max_file_store` from them (or from validated add-on configuration once `serviceradar-nats` is retired from `RELEASE_PACKAGES`).
For every preset the worst-case reservation, computed as for the Helm chart with `nats.replicas` equal to 1, SHALL NOT exceed 85% of `max_file_store`.
A Bazel test SHALL enforce this by parsing the NATS server configuration with the NATS configuration parser and the preset and sizes files into typed values, without reading component source. The test SHALL fail on a missing or unknown stream key, including the EventWriter fallback keys for `events`, `flows` and `ARANCINI_CAUSAL`, or a non-positive size.
The test SHALL also parse `docker-compose.yml` and the packaged systemd units into typed models and SHALL fail when a size-owning service does not load the selected preset (`env_file`) or the sizes file (`EnvironmentFile`). Once `"nats"` is retired from `RELEASE_PACKAGES`, the test SHALL classify the edge leaf alongside other native add-on services while continuing to validate `build/packaging/nats/config/jetstream-sizes.env` for as long as `PACKAGES["nats"]` remains in `build/packaging/packages.bzl`.

#### Scenario: Shipped Compose presets
- **GIVEN** the `small`, `medium` and `large` Compose presets and `docker/compose/nats.docker.conf`
- **WHEN** the budget test runs
- **THEN** each preset SHALL define every stream size explicitly
- **AND** the sum of every stream's `max_bytes` SHALL NOT exceed 85% of the parsed `max_file_store`

#### Scenario: Shipped packaged sizes
- **GIVEN** the packaged sizes file and `build/packaging/nats/config/nats-server.conf`
- **WHEN** the budget test runs
- **THEN** the same conditions SHALL hold

#### Scenario: A size is missing
- **GIVEN** a preset omits the size of one stream
- **WHEN** the budget test runs
- **THEN** the test SHALL fail and name the stream

#### Scenario: A service does not load the preset
- **GIVEN** a size-owning Compose service, or a packaged unit, that does not load the selected preset or sizes file
- **WHEN** the budget test runs
- **THEN** the test SHALL fail and name the service

#### Scenario: A preset overcommits
- **GIVEN** a shipped stream size is raised so the sum exceeds 85% of `max_file_store`
- **WHEN** the budget test runs
- **THEN** the test SHALL fail and name the streams and the limit

#### Scenario: Retired edge release package remains bounded via add-on config
- **GIVEN** `"nats"` is removed from `RELEASE_PACKAGES` and edge leaves run as the `nats-leaf` native add-on
- **WHEN** a `nats-leaf` add-on configuration is validated against `addons/nats-leaf/config.schema.json`
- **THEN** positive finite `jetstream_max_memory` and `jetstream_max_file` bounds SHALL be required
