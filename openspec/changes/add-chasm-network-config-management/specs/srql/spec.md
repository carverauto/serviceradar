## ADDED Requirements

### Requirement: Network Configuration SRQL Entities
SRQL SHALL expose `in:network_config_revisions`, `in:network_config_stanzas`, and `in:network_config_compliance` entities with RBAC-enforced access, supporting filtering by `device_uid`, `config_kind`, `source`, `stanza_kind`, `stanza_key`, `content_hash`, `body_hash`, `status`, `pack_name`, and text search predicates.
SRQL projections MUST return secret-scrubbed excerpts rather than unredacted secret lines by default.

#### Scenario: Query all routers whose BGP stanza changed in the last 7 days
- **GIVEN** decomposed revisions in `platform.network_config_stanzas`
- **WHEN** an operator executes `in:network_config_stanzas stanza_kind:router_bgp time:last_7d`
- **THEN** SRQL returns matching BGP stanzas with `device_uid`, `stanza_key`, `body_hash`, `facts`, and `retrieved_at`
