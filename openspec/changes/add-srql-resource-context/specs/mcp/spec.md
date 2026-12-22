## ADDED Requirements

### Requirement: Shared resource context through existing SRQL tools
MCP SHALL advertise supported resource projections through scoped catalog discovery and return the same scoped resource context and coverage through execute_srql as the JSON query API.

#### Scenario: Common client contract
- **WHEN** a permitted caller executes the same bounded query at the same check time against the same data through MCP and the JSON API
- **THEN** both return equivalent resource bindings, evidence and continuation semantics within their effective page limits
- **AND** MCP requires no provider-specific tool or separate resolver

#### Scenario: Discovery and authorization
- **WHEN** a caller lacks the source or inventory permission
- **THEN** the catalog does not offer that projection for the source
- **AND** executing it directly fails under the same scope
