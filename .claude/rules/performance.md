---
paths:
  - "perf/**"
  - "crates/fogar-bench/**"
---
# Speed, energy and memory

Requirements, not roles. Skills that help: `fogar-energy-budget`, `fogar-system-probe`.

- Targets (<1% CPU idle, <50 MB phys_footprint, <=0.5 wakeups/s) are MEASURED on the M2 with
  `perf/measure.sh`, against `perf/baselines/`; never assumed from Linux numbers. Every timer or thread a
  change adds is declared (name, period, QoS).
- `fogar-bench` compares before and after on one machine; it is not an energy figure. Do not build while
  someone measures.
- A finding has file and line, measured cost, proposed change, expected gain, risk and the command that
  reproduces the number. Without a measurement it is a hypothesis. "Nothing worth changing here" is a valid
  result.
- A change has a before and an after from the same script and machine. If the gain is not larger than the
  noise, drop it. Someone who did not write it repeats the measurement.
- Without access to the M2, deliver the exact measurement to run there and mark the gain as not verified.
