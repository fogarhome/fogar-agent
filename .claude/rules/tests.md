---
paths:
  - "crates/*/tests/**"
  - "crates/fogar-testkit/**"
  - "crates/fogar-testalloc/**"
---
# Tests

- Assert bounds, not exact instants. Paused-time tests use in-memory fakes (real sockets race the
  auto-advancing clock).
- Every soak keeps a leak canary that proves the probe fires.
- Never weaken an assertion to get green: report the failure instead.
