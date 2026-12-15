## Decisions
Use StarRocks for telemetry when enabled and preserve CNPG standalone aggregates. Partition counter differences by polling series before averaging rates and keep mount identity. Reject old inputs before fitting. Size retention for four prior weekly slots plus the current slot and refresh margin. Report warm-up until real evidence exists.

Scope incident identity by detector and series, keeping the spike identity stable. Store transition evidence as control-plane episode state before event suppression. Preserve historical records without guessing missing opening reasons. Read through the existing SRQL authorization boundary. Display separate evidence for opening and recovery when they are far apart.

## Rollout
Validate synthetic parity and lifecycle cases, apply additive schema before readers, roll core and web, then check newly produced rows and permissions. Roll back images together and leave additive data intact. Avoid shortening retention during rollback.
