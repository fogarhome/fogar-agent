---
paths:
  - "crates/fogar-agent-macos/src/audio/**"
  - "crates/fogar-agent-macos/src/rt/**"
  - "crates/fogar-agent-linux/src/audio.rs"
---
# Audio path

Skills that help: `fogar-realtime-audio`, `fogar-energy-budget`.

- Never allocate, lock, log or wake a Waker in the OS audio callback.
- The port delivers chunks through `EventSink::push` (tokio try_send): call it from the dsp thread, never
  from the RT thread.
- Contract suite: `fogar_testkit::audio_*_contract!`.
