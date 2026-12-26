---
paths:
  - "crates/fogar-ports/**"
  - "crates/fogar-testkit/**"
  - "crates/fogar-host/src/ipc_wire.rs"
---
# Contracts: ports and IPC

- They go first and alone: trait + fake + contract suite in one PR, merged before anyone builds on it.
- An IPC change bumps `IPC_VERSION` and touches ports, host wire types and `Wire.swift` in the same PR.
