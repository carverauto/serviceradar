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
- Route plans through one deployment-configured adapter in Web-NG. Require
  an authenticated scope, entity permission and authorization for every
  contributing source. Default to disabled.
- Apply the same contract to JSON, Arrow, query builder, catalog and MCP.
  Add an exact, bounded case lookup for MCP clients.
- Keep the provider implementation, data collection, storage, analysis and
  action execution outside this change. No provider is bundled or enabled
  by installing ServiceRadar.

## Impact

- Affected specs include srql and mcp.
- Affected code includes rust/srql, the translation boundary, Web-NG SRQL,
  permission catalog, builder, MCP tools, discovery and documentation.
- Existing SQL, graph and fleet queries retain their execution paths.
  No telemetry table, migration or new ingestion path is required.
