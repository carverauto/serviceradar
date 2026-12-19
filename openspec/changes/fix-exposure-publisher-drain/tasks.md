# Tasks: fix exposure publisher drain

- [ ] 1. Spec amendment (this change): proposal, design, spec deltas, `openspec validate fix-exposure-publisher-drain --strict` green on arrival with no errors.
- [ ] 2. Implement inline finalization and result handling as described in [design D1](design.md).
- [ ] 3. Legacy adopt-and-discard: queue-executed legacy `perform` (integer job id) completes when the scope row exists, inserts-if-absent plus ensure when absent, adopts the fleet-wide scope when `device_ord` is absent, cancels on an invalid scope; direct calls (nil id) keep the legacy contract byte-for-byte.
- [ ] 4. Clear `error` on `Scopes.complete/2`.
- [ ] 5. Fail-first DB tests on `codex_*` scratch databases: legacy adopt/discard/fleet-wide adopt/cancel; settle-mapping without StarRocks (incomplete, aborted, scan-error waits); existing publisher/scopes suites green.
- [ ] 6. Gate (`no-mistakes`, reviewer not claude), PR, `--merge`.
- [ ] 7. Demo measurement: completions per minute from scope rows written after the rollout vs the ~1/minute pre-fix baseline, reported with row evidence.
