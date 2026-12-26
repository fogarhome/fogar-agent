---
paths:
  - "apps/macos/**"
---
# Fogar Desktop

Read `apps/macos/README.md` and `DESIGN.md` first. Skills that help: `swiftui-performance-audit`,
`swift-concurrency-expert`, `write-swift`.

- `Wire.swift` is generated from `crates/fogar-host/src/ipc_wire.rs` (`scripts/gen-wire.sh`): never edit it
  by hand.
- Swift 6 with strict concurrency; UI state on the main actor, no blocking work there. Keep view bodies
  cheap and lists with stable identity.
- Swift compiles only on a Mac. From Linux, a change is NOT done until the `macos` CI job is green, and how
  it looks, scrolls or consumes is NOT verified until someone tries it on the M2.
- Never install, sign or restart the app on the user's Mac: that is `scripts/update-app.sh`, theirs.
