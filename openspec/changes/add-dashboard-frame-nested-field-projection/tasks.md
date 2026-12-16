## 1. Frame field projection

- [x] 1.1 Resolve a dotted `fields` entry into a map-valued column when no
      top-level key matches, and project it at the same nesting
      (`FrameRunner.project_result/2`).
- [x] 1.2 Omit paths that do not resolve, without leaving an empty parent; treat
      structs as leaves.
- [x] 1.3 Keep the whole column when it is declared alongside one of its paths,
      in either order.

## 2. Tests

- [x] 2.1 Unit tests in `frame_runner_test.exs` for nested projection, deep
      paths, unresolved paths, whole-column precedence, and an exact dotted
      top-level key.
- [x] 2.2 A `content_hash` test showing a narrowed frame ignores a moving
      unrequested key, while the whole column still moves.

## 3. Follow-ups (not in this change)

- [ ] 3.1 Push declared columns and JSON paths into the SRQL device select, so
      SQL stops reading columns a frame discards.
