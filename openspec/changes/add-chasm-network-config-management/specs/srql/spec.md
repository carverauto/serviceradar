## ADDED Requirements

### Requirement: Network Configuration SRQL Entities
SRQL SHALL expose `in:network_config_revisions`, `in:network_config_stanzas`, and `in:network_config_compliance` entities with RBAC-enforced access, supporting filtering by `device_uid`, `config_kind`, `source`, `stanza_kind`, `stanza_key`, `content_hash`, `body_hash`, `changed`, `status`, `pack_name`, and text search predicates.
SRQL projections MUST return secret-scrubbed excerpts rather than unredacted secret lines by default, and `in:network_config_revisions` / `in:network_config_stanzas` MUST expose chronological capture history (`captured_at`, `previous_revision_id`, `changed`) derived from `platform.network_config_captures` with stanza `changed` and `previous_body_hash` evaluated by comparing each capture's stanza `body_hash` against the matching `(stanza_kind, stanza_key)` in `capture.previous_revision_id`.

#### Scenario: Query all routers whose BGP stanza changed in the last 7 days
- **GIVEN** `sr:router-1` recorded a capture where its `router_bgp` stanza `body_hash` differed from `capture.previous_revision_id` (`changed: true`) and `sr:router-2` recorded an ACL-only capture whose `router_bgp` stanza `body_hash` matched `capture.previous_revision_id` (`changed: false`)
- **WHEN** an operator executes `in:network_config_stanzas stanza_kind:router_bgp changed:true time:last_7d`
- **THEN** SRQL returns `sr:router-1`'s changed BGP stanza with `device_uid`, `stanza_key`, `body_hash`, `previous_body_hash`, `changed: true`, `facts`, and `captured_at`
- **AND** `sr:router-2`'s unchanged BGP stanza from the ACL-only revision is excluded
