## ADDED Requirements

### Requirement: DB-Backed Singleton Runtime Feature Settings with Audit Trail
The system SHALL store deployment-scoped runtime feature toggle overrides in a singleton Ash resource `ServiceRadar.Security.RuntimeFeatureSettings` backed by `platform.runtime_feature_settings` with `AshPaperTrail` versioning surfaced in `ServiceRadar.Security.AuditHistory`.
Each toggle column SHALL be a nullable boolean where `NULL` inherits the deployment bootstrap default and `true` or `false` records an explicit operator override.

#### Scenario: Operator override is persisted and audited
- **WHEN** an authorized operator updates a runtime feature toggle override
- **THEN** the change SHALL persist on the singleton row in `platform.runtime_feature_settings`
- **AND** an `AshPaperTrail` version entry capturing the actor and changed attribute SHALL appear in Settings -> Audit -> History

#### Scenario: Clearing an override restores bootstrap inheritance
- **WHEN** an authorized operator sets a toggle override to `null`
- **THEN** the stored column SHALL return to `NULL`
- **AND** the effective value SHALL fall back to the deployment bootstrap default

### Requirement: Zero-Restart Cluster Propagation via ETS and PubSub
The system SHALL serve runtime feature toggle reads from a per-node ETS cache (`ServiceRadar.Security.RuntimeFeatureSettingsRuntime`) and SHALL invalidate and refresh all connected `web-ng` and `core-elx` replicas via `Phoenix.PubSub` after commit and on `:nodeup` reconnect, without requiring pod restarts.
Hot paths SHALL NOT issue database queries per request.

#### Scenario: Toggle change propagates across replicas without restart
- **GIVEN** two running replicas (`web-ng` and `core-elx`) with cached toggle values
- **WHEN** an operator flips a toggle through the API or Settings UI
- **THEN** a post-commit broadcast on `"runtime_feature_settings:changed"` SHALL refresh the ETS cache on both replicas
- **AND** subsequent evaluations SHALL reflect the new value without restarting either pod

#### Scenario: Reconnecting node refreshes potentially missed updates
- **WHEN** a node reconnects after a transient cluster partition (`:nodeup`)
- **THEN** `RuntimeFeatureSettingsRuntime` SHALL reload the singleton row from CNPG into its local ETS cache

### Requirement: Precedence and Infrastructure Availability Separation
The system SHALL treat explicit CNPG overrides as authoritative over Helm/env bootstrap defaults, while keeping deployment-level infrastructure and entitlement availability gates cleanly separated from operator toggles.
An operator toggle SHALL NOT force-enable a capability whose required sidecar, license entitlement, Secret mount, or local runtime asset is unavailable.

#### Scenario: Helm value acts only as initial bootstrap default
- **GIVEN** a deployment booted with an env/Helm default of `false` and no DB override (`NULL`)
- **WHEN** an operator sets the DB override to `true`
- **THEN** the effective value SHALL be `true` with `source: "database"`
- **AND** restarting with the same env/Helm value SHALL keep the effective value `true`

#### Scenario: Missing infrastructure dependency reports unavailable
- **GIVEN** a required sidecar, Secret mount, or local MMDB file is absent on the deployment
- **WHEN** an operator reads or attempts to enable the dependent toggle
- **THEN** the API and UI SHALL report `availability.available: false` with a concrete reason
- **AND** the runtime effective state SHALL remain disabled until the dependency is provisioned

### Requirement: API-First Per-Group RBAC and Narrow-Scope Protection
The system SHALL expose authenticated, RBAC-protected HTTP/JSON endpoints (`GET /api/v1/settings/runtime-features`, `GET /api/v1/settings/runtime-features/:group`, and `PATCH /api/v1/settings/runtime-features/:group`) backed by per-group Ash update actions, and SHALL deny mutation access to narrow-scoped mobile/CLI tokens via `ServiceRadarWebNGWeb.Auth.NarrowScopes`.
Responses SHALL include `effective_enabled`, `db_override`, `bootstrap_default`, `source`, `availability`, and `requires_permission`.

#### Scenario: Caller can read and mutate only permitted toggle groups
- **GIVEN** an authenticated operator holding `settings.prefix_tags.manage` but not `settings.mcp.manage`
- **WHEN** the operator calls `GET /api/v1/settings/runtime-features`
- **THEN** the `prefix_tags` group SHALL be included and the `mcp` group SHALL be omitted
- **AND** `PATCH /api/v1/settings/runtime-features/mcp` SHALL return `403 Forbidden`

#### Scenario: Narrow-scoped client token cannot mutate runtime features
- **GIVEN** a narrow-scoped mobile or CLI bearer token
- **WHEN** it calls `PATCH /api/v1/settings/runtime-features/mcp`
- **THEN** `NarrowScopes` SHALL reject the request

### Requirement: Toggleable Settings Pages Remain Visible in Navigation
The system SHALL keep Settings pages that own DB-backed runtime feature toggles visible in `ServiceRadarWebNGWeb.Settings.Catalog` for permitted users regardless of whether the feature is currently enabled, rendering an explicit toggle control and status banner instead of hiding the route behind a boot-time `feature_flag`.

#### Scenario: Disabled MCP and Remote Access pages stay discoverable
- **GIVEN** `mcp_enabled`, `remote_access_ssh_enabled`, and `remote_access_desktop_rdp_enabled` are all `false`
- **WHEN** a permitted administrator opens Settings navigation
- **THEN** `/settings/mcp-sessions`, `/settings/networks/host-keys`, and `/settings/networks/desktop-targets` SHALL appear in the nav tree
- **AND** each page SHALL display a disabled-state status banner with a toggle to enable the capability
