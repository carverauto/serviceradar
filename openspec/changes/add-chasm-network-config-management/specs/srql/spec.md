## ADDED Requirements

### Requirement: Network Configuration SRQL Entities
SRQL SHALL expose `in:network_config_revisions`, `in:network_config_stanzas`, `in:network_config_compliance`, and `in:ncm_executions` entities gated by explicit RBAC permissions (`ncm.configs.view` for config revisions, stanzas, and compliance; `ncm.configs.view` or `ncm.scripts.execute` or `ncm.diagnostics.run` for executions), supporting filtering by `device_uid`, `config_kind`, `source`, `stanza_kind`, `parent_stanza_key`, `stanza_key`, `content_hash`, `body_hash`, `changed`, `change_type`, `status`, `state`, `kind`, `pack_name`, and text search predicates.

#### Scenario: Unauthorized caller is denied NCM SRQL entities
- **WHEN** a caller lacking `ncm.configs.view` queries `in:network_config_revisions` or `in:network_config_stanzas`
- **THEN** SRQL entity access refuses the query before returning any configuration rows

### Requirement: SRQL Capture History and Stanza Drift
`in:network_config_revisions` and `in:network_config_stanzas` SHALL project `captured_at` and `previous_revision_id` from `platform.network_config_captures`. Revision rows SHALL use the capture's `changed` flag. Stanza rows SHALL expose `change_type` from [Stanza Drift Across Captures](../network-config-management/spec.md#requirement-stanza-drift-across-captures) and set `changed` to true only for `added`, `modified`, or `removed` stanzas.

#### Scenario: Query routers whose BGP stanza changed in the last 7 days
- **GIVEN** `sr:router-1` modified its `router_bgp` stanza, `sr:router-3` removed its `router_bgp` stanza, and `sr:router-2` recorded an ACL-only change
- **WHEN** an authorized operator executes `in:network_config_stanzas stanza_kind:router_bgp changed:true time:last_7d`
- **THEN** SRQL returns `sr:router-1` (`change_type: "modified"`) and `sr:router-3` (`change_type: "removed"`) with `device_uid`, `parent_stanza_key`, `stanza_key`, `body_hash`, `previous_body_hash`, `change_type`, `changed: true`, `facts`, and `captured_at`, excluding `sr:router-2`
