## ADDED Requirements

### Requirement: Survey data has a platform-neutral contract
The system SHALL define the survey session bundle, observation streams, coordinate frame, clocks and Sidekick API in a versioned contract that does not depend on any mobile platform.
The Swift, Rust and Elixir implementations MUST be tested against the same synthetic vectors, and a Kotlin test MUST decode them.

#### Scenario: Schema drift
- **WHEN** one implementation changes a stream field without updating the contract
- **THEN** its contract test fails

#### Scenario: Newer bundle
- **WHEN** a reader opens a bundle with an unsupported major version
- **THEN** it refuses it with a clear reason and leaves it unchanged

### Requirement: Room geometry is optional
The system SHALL accept, store and review a survey that has poses and RF observations but no room geometry, and SHALL record which capabilities the capturing device had.

#### Scenario: Survey without a floor plan
- **WHEN** a survey without room geometry is uploaded
- **THEN** its heatmap is reviewable over the walked path
- **AND** the review says no floor plan was captured
