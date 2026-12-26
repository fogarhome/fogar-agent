---
paths:
  - "crates/fogar-agent-macos/**"
  - "crates/fogar-agentd/src/platform_macos.rs"
---
# macOS adapters

Skills that help: `fogar-macos-daemon`, `fogar-secure-rust`.

- All the agent's unsafe FFI lives in adapter crates, each block with `// SAFETY:`; Apple crates only under
  `[target.'cfg(target_os = "macos")']`.
- This does not compile on Linux: a change is NOT done until the `macos` CI job is green, and behaviour
  (TCC, launchd, Keychain) is NOT verified until run on the M2.
