## ADDED Requirements

### Requirement: MCP exposes docs search
The MCP server SHALL expose a read-only `search_docs` tool backed by `ServiceRadar.Docs.search/2`. It SHALL be available to every authenticated MCP user without SRQL entity permissions, and SHALL share the existing MCP rate limits and audit logging. The MCP instructions SHALL direct docs questions to `search_docs` and keep `lookup_srql_docs` for SRQL syntax.

#### Scenario: Docs question from an MCP client
- **WHEN** an MCP client calls `search_docs` with "how do I install the edge agent"
- **THEN** it receives ranked passages with published docs URLs it can cite

#### Scenario: User without SRQL permissions
- **WHEN** an authenticated MCP user who lacks `observability.metrics.view` calls `search_docs`
- **THEN** the call succeeds, because docs are public reference data
