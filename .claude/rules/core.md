---
paths:
  - "crates/fogar-core/**"
  - "crates/fogar-proto/**"
  - "crates/fogar-host/**"
---
# Core, protocol and host

Skills that help: `fogar-longrun-reliability`, `fogar-hexagonal-slices`.

- Core and proto: no OS APIs, no platform cfg, time only via the `Clock` port.
- Spawn only through owned `TaskTracker`/`JoinSet`; every queue bounded, with its policy in `queues.rs`;
  every outside await under a deadline; only cancel-safe `select!` branches.
- Acceptance tests in `crates/fogar-core/tests/` run in paused time with fakes.
- Done = `cargo test -p fogar-core -p fogar-archtest` (and the crate you touched) + clippy green, and the
  soak test still flat.
