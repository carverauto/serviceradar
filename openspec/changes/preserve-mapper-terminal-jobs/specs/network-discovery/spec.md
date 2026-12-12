## ADDED Requirements

### Requirement: Stable terminal mapper jobs

The mapper SHALL admit a queued job at most once. A canceled or failed job
SHALL NOT return to running or report success. The mapper SHALL publish
results only when the job has no outstanding writers.
An accepted asynchronous gRPC discovery job SHALL have a lifetime independent
of the initiating RPC.

#### Scenario: Canceled queue entry
- **GIVEN** an accepted job is waiting for a worker
- **WHEN** cancellation is acknowledged before the worker claims it
- **THEN** the worker skips the stale entry without starting any stage
- **AND** the terminal status and results remain unchanged

#### Scenario: Cancellation with work in progress
- **GIVEN** a worker has claimed a job and has an outstanding writer
- **WHEN** the operator cancels the job twice
- **THEN** both cancellations succeed and the status remains canceled
- **AND** the worker drains outstanding work before publishing the partial results
- **AND** a results read before the worker drains reports that the job is still active

#### Scenario: Failure before finalization
- **WHEN** finalization follows a failed discovery stage
- **THEN** the job retains a failed or canceled outcome and never reports success

#### Scenario: Accepted gRPC request ends
- **GIVEN** `StartDiscovery` has successfully returned a discovery ID
- **WHEN** the unary RPC context ends
- **THEN** the mapper continues the accepted job under the engine's lifecycle
