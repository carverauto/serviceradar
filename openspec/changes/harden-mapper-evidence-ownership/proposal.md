# Change: Make mapper interface ownership reproducible

## Why

The same numeric index can occur on many devices. Merging controller and
interface-table observations in arrival order can bind a physical link to
the wrong name. A shared short hostname can similarly pick an arbitrary
device during a recursive job.

## What Changes

- Resolve the reporting device before naming a port. Prefer an exact device
  ID and use an address only for an unambiguous fallback.
- Preserve the interface-table name over generated controller labels and
  leave equal-strength conflicts unresolved across replay and deduplication.
- Keep ambiguous aliases out of recursive decisions, with explicit management
  addresses preserved. Keep the original job scope and recursion controls.
- Exercise the publication boundary with generated
  observations, replay permutations and native Go fuzzing.

## Impact

The mapper still publishes typed observations. The change uses the existing
Rapid dependency in tests. It adds no new collection protocol or credential.
