## ADDED Requirements

### Requirement: MCP Runtime Toggles Are DB-Backed Without Pod Restart
The system SHALL evaluate `mcp_enabled` and `mcp_client_credentials_enabled` from `ServiceRadar.Security.RuntimeFeatureSettingsRuntime` for `/mcp`, OAuth discovery metadata endpoints, OAuth authorization/token flows, and `/api/v1/mcp-sessions`, using existing `SERVICERADAR_MCP_*` env vars only as bootstrap defaults when no DB override exists.

#### Scenario: Enabling MCP from Settings UI activates /mcp immediately
- **GIVEN** `SERVICERADAR_MCP_ENABLED=false` at boot and no DB override exists
- **WHEN** an authorized operator enables `mcp_enabled` on `/settings/mcp-sessions` or via `PATCH /api/v1/settings/runtime-features/mcp`
- **THEN** `/mcp` and `/.well-known/oauth-protected-resource` SHALL stop returning `404` across all `web-ng` replicas without restarting pods

#### Scenario: Disabling MCP client credentials rejects new client_credentials grants
- **GIVEN** `mcp_enabled` is `true`
- **WHEN** an authorized operator sets `mcp_client_credentials_enabled` to `false`
- **THEN** `grant_type=client_credentials` token requests requesting the `mcp` scope SHALL be rejected immediately without restarting pods
- **AND** existing interactive SSO authorization-code MCP flows SHALL remain available

### Requirement: Remote Access Protocol Toggles Are DB-Backed and Separated from Secret Availability
The system SHALL evaluate `remote_access_ssh_enabled`, `remote_access_desktop_rdp_enabled`, `remote_access_app_enabled`, `remote_access_tcp_enabled`, `remote_access_browser_key_remember_enabled`, `remote_access_ssh_ca_signer_enabled`, `remote_access_ssh_host_key_skip_verify_enabled`, `remote_access_target_host_override_enabled`, and `remote_access_target_port_override_enabled` from `ServiceRadar.Security.RuntimeFeatureSettingsRuntime`, surfacing controls on `/settings/networks/host-keys` and `/settings/networks/desktop-targets` without hiding either page behind a boot-time `feature_flag`.
Enabling `remote_access_ssh_ca_signer_enabled` SHALL require the infrastructure availability gate confirming the signer binary and CA key Secret mount are present.

#### Scenario: Enabling SSH CA signer without mounted Secret fails closed
- **GIVEN** the deployment has no SSH CA signer key Secret mounted
- **WHEN** an operator views `/settings/networks/host-keys`
- **THEN** the SSH CA signer toggle SHALL report `availability.available: false` with the missing mount reason
- **AND** enabling the toggle SHALL NOT activate unsigned CA execution

#### Scenario: Toggling Remote Access app or TCP takes effect without restart
- **WHEN** an authorized operator disables `remote_access_app_enabled` on `/settings/networks/desktop-targets` or via `PATCH /api/v1/settings/runtime-features/remote_access`
- **THEN** subsequent application target intent creation requests SHALL immediately return the disabled error across all `web-ng` replicas
