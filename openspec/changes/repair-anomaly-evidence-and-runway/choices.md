# Decisions

- Retain the existing spike finding key and add detector namespaces for drift and central seasonal verdicts. Reuse active rows only within a detector. Historical mixed evidence cannot be reconstructed.
- Record changes in the registry transaction. Keep the opening and latest 99 changes in the dialog. Apply the per-hour update budget to intermediate evidence while keeping lifecycle boundaries.
- Use three hours for hourly forecast input freshness, eight days for a weekly slot and 48 hours for profile expiry from the newest source observation. These allow for delayed refresh without renewing an old observation. Six weeks of metrics retention gives four historical weekly observations plus margin.
- Apply the burst gate to each signal's own direction. Validate ordering with a bounded two-detector, two-producer TLC model and real PostgreSQL traces. This does not prove floating-point calibration or concurrency in the database.
- Share existing event permissions for episode search. Only selected evidence fields cross the query boundary.
