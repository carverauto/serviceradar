# Restore trustworthy anomaly evidence and runway

## Why
Specialized hourly readers can continue using frozen aggregates after a warehouse cutover. The latest verdict can overwrite the opening explanation and a different detector can reuse the same incident. Event search cannot reconstruct suppressed transitions.

## What Changes
- Route interface rates and mount usage to the active backend. Enforce source freshness independently of worker success and require sufficient matching historical weeks.
- Keep detector identities distinct. Preserve opening evidence and lifecycle transitions independently of event suppression.
- Expose authorized episode and transition queries and display observations, expected ranges, confirmation, suppression, recovery and forecast uncertainty.

## Impact
Affects anomaly-detection, capacity-forecasting, srql and mcp. Existing incomplete history stays explicitly incomplete. No synthetic backfill of missing observations.
