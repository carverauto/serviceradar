## ADDED Requirements

### Requirement: Network Configuration SRQL Entities
SRQL SHALL expose `in:network_config_revisions`, `in:network_config_stanzas`, and `in:network_config_compliance` entities with RBAC-enforced access, supporting filtering by `device_uid`, `config_kind`, `source`, `stanza_kind`, `parent_stanza_key`, `stanza_key`, `content_hash`, `body_hash`, `changed`, `change_type`, `status`, `pack_name`, and text search predicates.
Excerpts MUST default to secret-scrubbed text.

#### Scenario: Search respects access controls
- **WHEN** a reader searches a revision containing credentials
- **THEN** default excerpts omit secret values

### Requirement: SRQL Capture History and Stanza Drift
`in:network_config_revisions` and `in:network_config_stanzas` SHALL project `captured_at` and `previous_revision_id` from `platform.network_config_captures`. Revision rows SHALL use the capture's `changed` flag. Stanza rows SHALL expose `change_type` from [Stanza Drift Across Captures](../network-config-management/spec.md#requirement-stanza-drift-across-captures) and set `changed` to true only for added, modified or removed stanzas.

#### Scenario: Query all routers whose BGP stanza was added, modified, or removed in the last 7 days
- **GIVEN** `sr:router-1` recorded a capture where its `router_bgp` stanza `body_hash` changed (`change_type: "modified"`, `changed: true`), `sr:router-3` recorded a capture removing its `router_bgp` stanza (`change_type: "removed"`, `changed: true`, `body_hash: null`), and `sr:router-2` recorded an ACL-only capture whose `router_bgp` stanza `(stanza_kind, parent_stanza_key, stanza_key)` and `body_hash` matched `capture.previous_revision_id` (`change_type: "unchanged"`, `changed: false`)
- **WHEN** an operator executes `in:network_config_stanzas stanza_kind:router_bgp changed:true time:last_7d`
- **THEN** SRQL returns both `sr:router-1` (`change_type: "modified"`) and `sr:router-3` (`change_type: "removed"`) with `device_uid`, `parent_stanza_key`, `stanza_key`, `body_hash`, `previous_body_hash`, `change_type`, `changed: true`, `facts`, and `captured_at`
- **AND** `sr:router-2`'s unchanged BGP stanza from the ACL-only capture is excluded, and nested stanzas sharing the same `stanza_key` under distinct `parent_stanza_key` paths are tracked independently
