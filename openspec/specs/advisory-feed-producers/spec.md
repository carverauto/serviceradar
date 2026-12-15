# advisory-feed-producers Specification

## Purpose
Handle retired advisory feed batch submissions from plugins and add-ons by dropping the batches with a logged reason while processing the rest of the result.

## Requirements

### Requirement: Submitted Advisory Batches Are Dropped With A Reason

Core SHALL accept results of plugins and add-ons that contain advisory batches,
SHALL drop the batches, and SHALL log the reason. The rest of the result SHALL be
processed.

#### Scenario: Plugin submits an advisory batch

- **WHEN** a plugin result contains an advisory batch
- **THEN** core SHALL log that the batch was dropped and why
- **AND** it SHALL NOT repeat the delivery because of the batch
