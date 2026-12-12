## Decisions

An ifIndex belongs to the reporting device. Use a stable ID when both sides
provide one. If one side lacks it, an unambiguous management address can
supply the missing identity. Two different owners of the same address limit
the usefulness of that address even when their port names happen to agree.
Explicit adapter labels are retained. A missing label remains representable
by the existing indexed endpoint.

Treat repeated observations of a label as one assertion. Preserve a conflict
between equally authoritative labels even after another duplicate arrives.
Rank a native name above an interface description, then a generated controller
label, then an index-only fallback. Preserve that rank before merging. Keep data belonging
to different devices separate through the final publication step.

Recursive identity lookup must preserve disagreements. Keep short names in
a separate namespace from exact IDs, and use a name only if it resolves to
one address. A job that already knows a management address need not infer it
again. Replaying a batch must produce the same set independent of ordering.

## Verification

Exercise the real mapper on generated synthetic observations with no live
network or device inputs. Use an independent expectation, replay updates,
and vary the order, aliases, and competing owners. Run the same properties
in ordinary tests and Go fuzz mode. Save reproducible minimal examples as
synthetic regression cases.
