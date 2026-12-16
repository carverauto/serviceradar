# Change: Read optional case and recommendation data through SRQL

## Why

An installation may have a separate service that owns operational cases and
recommendations. Operators should be able to query authorized records with
their existing SRQL clients. The host needs a way to execute these reads
without knowing the service's database layout or accepting arbitrary query
destinations.

## What Changes

- Add two optional, read-only entities, `in:cases` and `in:recommendations`.
  Use the existing SRQL parser and a typed provider plan.
- Return the latest revision of each record by default. Add an opt-in
  `history:true` mode that returns retained revisions for one exact case.
- Route plans through one deployment-configured adapter in Web-NG. Require
  an authenticated scope, entity permission and authorization for every
  contributing source. Default to disabled.
- Paginate with host-signed cursors that freeze the first page's resolved
  time interval, so relative and default windows stay stable across pages.
- Apply the same contract to JSON, Arrow, query builder, catalog and MCP.
  MCP clients read both entities only through the existing `execute_srql`
  tool and scoped discovery. `execute_srql` gains an optional `cursor`
  argument for continuation pages. No new MCP tool is added.
- Keep the provider implementation, data collection, storage, analysis and
  action execution outside this change. No provider is bundled or enabled
  by installing ServiceRadar.

## Impact

- Affected specs include srql and mcp.
- Affected code includes rust/srql, the translation boundary, Web-NG SRQL,
  permission catalog, builder, MCP discovery and documentation.
- Existing SQL, graph and fleet queries retain their execution paths and
  cursor handling. The MCP tool list is unchanged.
  No telemetry table, migration or new ingestion path is required.
