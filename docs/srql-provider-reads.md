# Scoped SRQL read adapters

Web-NG has no provider configured by default. The two permissions
`observability.cases.view` and `observability.recommendations.view` have no
default roles. Grant each independently through a permission profile.
Existing API and MCP access requirements still apply.

## Discovery

`GET /api/srql/catalog` and MCP `get_srql_catalog` include each of `cases`
and `recommendations` only when the adapter returns a valid declaration for
that entity and the caller holds its grant. Otherwise the entity is absent.
These entries are not part of the static catalog, and a cases grant does not
reveal recommendations.

The catalog field lists are the predicates offered for that entity.
`result_fields` lists declared output columns, including columns that are not
filters. `history` is true only when the declaration offers retained revisions.
Compact-editor and Monaco completions follow that catalog entry. A catalog hit
does not authorize the read; each query checks the grant again.

## Deployment

Only a trusted module included in the release can implement
`ServiceRadarWebNG.SRQL.Provider`. Set the `:srql_provider` key of the
`:serviceradar_web_ng` application to that module in deployment configuration
after qualifying the adapter against the checks below. Omitting the key
disables reads. A configuration change in a release requires a rollout to
all Web-NG replicas. No provider is bundled here.

Before activation, verify peer authentication, principal binding, response
size limits, timeout and no automatic retries for any remote transport.
The module receives the authenticated scope locally. Never send the scope,
user credentials or raw SRQL to a peer. Check entitlement on every request.
Only expose data when current source visibility is known. Select the latest
revision before checking visibility so that withholding it cannot reveal an
older revision. For history, check each revision separately. Apply the
visibility decision before predicates, counts and page boundaries, including
the determination of whether more rows exist.

## Version 1

The capabilities callback returns a map with `version` equal to 1 and
`entities` keyed by enabled entity name. Each value declares `history` as
a boolean and `fields` as a list including id, case_id, revision and
updated_at. Invalid declarations invalidate the provider. See
`Provider.Schema` for allowed fields and bounds. Strings for identifiers
must use 1 to 256 printable non-space ASCII bytes. Revisions are positive
signed 64-bit integers. Supply UTC timestamps. Missing optional values
become null. Return only declared fields.

The read callback receives the Rust plan without the cursor. For a
continuation, use the supplied snapshot, frozen time_range and exclusive
after key. Never resolve time_spec again. Sort by updated_at, id and
revision descending. For grouped counts order by group ascending with
nulls last and use the group value as the exclusive key. Return the
group field and requested count alias only. A page contains version 1,
rows, a stable opaque snapshot identifier and boolean has_more. Only
full pages can have more rows. Return the snapshot_released error if
the referenced snapshot is gone. Treat signed cursors as readable by
the caller and keep secrets out of snapshot identifiers.

## Verification and rollback

With synthetic data, compare JSON and Arrow results and continue across
formats with a changed limit. Check that unauthorized reads return
forbidden, missing records yield an empty success, and an unavailable
provider yields an error. A continuation expires after five minutes.
Restart the query on expiry or snapshot release. To revoke access, remove
the grant and verify a fresh request with the old cursor is denied. To
roll back, remove the adapter configuration and verify authorized queries
return provider_disabled on every replica. Confirm fleet and ordinary
SQL queries still work.
