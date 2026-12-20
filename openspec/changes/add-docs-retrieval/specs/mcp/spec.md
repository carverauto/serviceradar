## ADDED Requirements

### Requirement: MCP exposes docs search
The MCP server SHALL expose a read-only `search_docs` tool backed by `ServiceRadar.Docs.search/2`. It SHALL be available to every authenticated MCP user without SRQL entity permissions, and SHALL share the existing MCP rate limits and audit logging. The MCP instructions SHALL direct docs questions to `search_docs` and keep `lookup_srql_docs` for SRQL syntax.

#### Scenario: Docs question from an MCP client
- **WHEN** an MCP client calls `search_docs` with "how do I install the edge agent"
- **THEN** it receives ranked passages with published docs URLs it can cite and node IDs it can pass to `read_doc_section`

#### Scenario: User without SRQL permissions
- **WHEN** an authenticated MCP user who lacks `observability.metrics.view` calls `search_docs`
- **THEN** the call succeeds, because docs are public reference data

### Requirement: MCP exposes docs tree navigation
The MCP server SHALL expose read-only `docs_outline` and `read_doc_section` tools, backed by `ServiceRadar.Docs.outline/1` and `ServiceRadar.Docs.read_section/1`, with the same access rules as `search_docs`. The MCP instructions SHALL tell clients to search first, then read the outline or whole sections for context.

#### Scenario: Client reads a whole section
- **WHEN** an MCP client calls `read_doc_section` with a node ID returned by `search_docs` or `docs_outline`
- **THEN** it receives that section's text and URL without needing SRQL permissions
