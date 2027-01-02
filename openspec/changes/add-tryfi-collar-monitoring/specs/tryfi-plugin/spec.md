## ADDED Requirements

### Requirement: Unified CNPG Credential Rule Registration and Host-Injected Authentication
The plugin SHALL declare an `integrations.credential_profiles` entry in `go/cmd/wasm-plugins/tryfi/plugin.yaml` for `provider: tryfi` (`credential_kind: username_password`, `purposes: [inventory_telemetry]`, `scope_types: [agent]`, `provisioning.mode: producer_schedule`) and authenticate exclusively through the agent host's `form_urlencoded` credential broker grant scoped to `POST https://api.tryfi.com:443/auth/login`.
The plugin MUST NOT accept plaintext passwords in assignment configuration or emit credentials, session cookies, or `sessionId` values in results, telemetry, or logs.

#### Scenario: Login uses host-injected form credentials and extracts session cookie
- **GIVEN** a TryFi producer schedule run with a `tryfi_login` `form_urlencoded` grant scoped to `POST https://api.tryfi.com/auth/login` and a non-injecting `tryfi_graphql` grant scoped to `POST https://api.tryfi.com/graphql`
- **WHEN** the plugin initiates a poll cycle
- **THEN** it issues `POST https://api.tryfi.com/auth/login` with an empty form body and `ResponseMode: "envelope"` so the agent host injects form credentials via the `tryfi_login` grant matching `allow` rules
- **AND** it extracts `Set-Cookie` values for subsequent `POST https://api.tryfi.com/graphql` requests authorized by `tryfi_graphql` without receiving the account password or logging credentials or cookies

#### Scenario: HTTP 200 login error or 401 session expiry is handled safely
- **GIVEN** a TryFi login response returning HTTP 200 with a JSON `error` object or a GraphQL response returning HTTP 401 or a GraphQL `Unauthorized` error
- **WHEN** the plugin processes the response
- **THEN** a login error fails the poll with a scrubbed diagnostic without retrying endlessly
- **AND** a GraphQL auth expiry re-authenticates at most once per poll cycle while per-collar GraphQL refusals produce a warning in the result without triggering another login

### Requirement: Null-Safe Modern TryFi GraphQL Polling
The plugin SHALL query `https://api.tryfi.com/graphql` across all households in `currentUser.userHouseholds` using current non-deprecated TryFi GraphQL fields (`homeLocation`, `ongoingActivity`, `currentActivitySummary(period: DAILY)`, and `restFeed(cursor: null, period: DAY)`), omitting removed fields (`homeCityState`, `walksVersion`, `batteryHealth`, `restSummaryFeed`).
The plugin MUST isolate null or missing optional fields (collarless pets where `device == null`, bases with `position == null`, empty walk `positions`, null user names, `UnavailableRestSummaryData`, and hardware-variant optional fields such as `isCharging`, `temperature`, and `stepGoal`), preserve server-reported timestamps (`lastReportTimestamp`, `infoLastUpdated`), restrict egress strictly to `api.tryfi.com:443`, and never issue mutating TryFi actions.

#### Scenario: Household with a collarless pet and null base position still reports healthy collared pets
- **GIVEN** a multi-household TryFi GraphQL response containing one collared pet with valid coordinates, one collarless pet (`device: null`), one base with `position: null`, and an `UnavailableRestSummaryData` rest block
- **WHEN** the plugin executes a poll
- **THEN** telemetry and geofence evaluation succeed for the collared pet without crashing or aborting the household
- **AND** emitted `location_age_seconds` and event timestamps reflect the server's `lastReportTimestamp` rather than overwriting server timestamps with local wall-clock time

### Requirement: Hybrid Geofence Evaluation and Scoped OCSF Condition Alerting
The plugin SHALL evaluate each collared pet's latest coordinates against operator-configured `allowed_zones` (supporting both Haversine circle zones `{center_lat, center_lon, radius_m}` and ray-casting polygon zones `[[lon, lat], ...]`, accounting for optional `error_radius_buffer_m`) and emit `serviceradar.metric.v1` telemetry alongside scoped OCSF condition events (`com.carverauto.tryfi.alert`, `class_uid: 1008`, `type_uid: 100801`) closed by a `condition_scope_complete` marker with `active_condition_keys`.

#### Scenario: Pet leaving an allowed zone raises a scoped breach event and returning clears it
- **GIVEN** an allowed polygon or circle zone configured for a pet
- **WHEN** a poll observes the pet outside all applicable allowed zones beyond the configured `error_radius_buffer_m`
- **THEN** the plugin emits `tryfi.pet.in_allowed_zone = 0`, positive `tryfi.pet.distance_outside_zone_m`, and an OCSF condition event with `unmapped.condition_key: "tryfi:<pet_id>:geofence"`, `unmapped.condition_scope: "tryfi:<household_id>"`, and `unmapped.level: "critical"`
- **AND** when a subsequent poll observes the pet back inside an allowed zone, the `condition_scope_complete` event omits `tryfi:<pet_id>:geofence` from `active_condition_keys` so the agent debouncer synthesizes a `level: ok` recovery event

#### Scenario: LOST_DOG mode and low battery emit independent scoped conditions
- **GIVEN** a collared pet reporting `operationParams.mode == "LOST_DOG"` or `batteryPercent <= low_battery_warn_pct`
- **WHEN** the plugin executes a poll
- **THEN** it emits independent scoped OCSF condition events for `tryfi:<pet_id>:lost_mode` (`critical`) and/or `tryfi:<pet_id>:low_battery` (`warning` or `critical`) alongside `tryfi.pet.lost_mode` and `tryfi.pet.battery_percent` metrics
