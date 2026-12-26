# AGENTS.md

<!-- BEGIN:fogar-skills -->
## Agent skills (all AI agents)

This repo ships its own skills so every agent has them, whether or not they are installed
on the machine. The same skills are in two places, as real copies:

- `.agents/skills/<name>/SKILL.md`: read by OpenClaw, Codex and other Agent Skills hosts.
- `.claude/skills/<name>/SKILL.md`: read by Claude Code (invoke by name, e.g. `/code-review`).
- Any other agent: before a task that matches the lists below, open that skill's `SKILL.md`
  and follow it. Paths inside a skill are relative to its folder.

Shared skills come from [fogarhome/fogar-skills](https://github.com/fogarhome/fogar-skills), where every
third-party skill is security-audited before use, and are overwritten by the weekly sync: change them
there. This repo's own skills are edited in `.claude/skills/` and mirrored to `.agents/skills/`.

### When to use what

- **Reviewing a diff or PR before merge** → code-review + differential-review (security-focused); add the stack reviewer (rust-review, ha-review, swiftui-pro, vercel-react-best-practices)
- **Any change touching auth, network input, secrets, IPC, file paths, crypto or dependencies** → security-audit (focused mode) + sharp-edges; confirm findings with fp-check before reporting
- **A bug or vulnerability was found** → variant-analysis to find the same pattern elsewhere
- **Mapping the attack surface** → entry-point-analyzer
- **Adding or bumping dependencies** → supply-chain-risk-auditor
- **Editing GitHub Actions, especially ones that run AI agents** → agentic-actions-auditor
- **Full audit / critique / improvement pass** → repo-audit (orchestrates the rest)
- **Choosing or recording a technical decision** → architecture
- **Deciding what to refactor or clean up** → tech-debt
- **Planning or judging tests** → testing-strategy; property-based-testing for parsers/serialisers/state machines; mutation-testing to check tests can fail
- **Rust: unsafe, async, FFI, parsing untrusted input** → rust-review; cargo-fuzz for parsers and protocol code
- **Writing or reviewing Swift / SwiftUI** → write-swift while writing; swiftui-expert-skill or swiftui-pro for review; swift-concurrency-expert; swiftui-performance-audit
- **Any code change (always on)** → Ponytail rules below: smallest complete change; ponytail-review on diffs, ponytail-audit / ponytail-debt for bloat
- **Building or reshaping UI** → impeccable (shape → craft → polish) with no-ui-slop; uxkin-research for real-app references; learn-taste to capture what the user likes
- **macOS app UI** → apple-design + macos-design-guidelines
- **Motion, transitions, gestures** → emil-design-eng for principles; animate / choreograph to build; review-animations and animation-performance to check; remove-animations for reduced motion
- **Critiquing or auditing existing UI** → impeccable critique/audit (its finish-reviewer agent did not see the build) + break-ui with worst-case data + accessibility-review; on motion add review-animations
- **Interface text, errors, empty states** → ux-copy
- **A task keeps needing knowledge no skill here covers** → skill-scout (finds and audits; never installs)

Use them in every development, review, audit, critique and improvement flow, not only when asked.
When a job needs several skills, decide yourself how to split it across subagents. Have findings
challenged by someone who did not produce them before reporting.

### Skills in this repo

Each skill says when to use it in the `description` of its `SKILL.md`.

- Shared: `accessibility-review`, `agentic-actions-auditor`, `animate`, `animation-performance`, `animation-vocabulary`, `apple-design`, `architecture`, `break-ui`, `cargo-fuzz`, `choreograph`, `code-review`, `differential-review`, `emil-design-eng`, `entry-point-analyzer`, `find-animation-opportunities`, `fp-check`, `gestures`, `impeccable`, `improve-animations`, `learn-taste`, `macos-design-guidelines`, `mutation-testing`, `no-ui-slop`, `ponytail`, `ponytail-audit`, `ponytail-debt`, `ponytail-gain`, `ponytail-help`, `ponytail-review`, `property-based-testing`, `remove-animations`, `repo-audit`, `review-animations`, `rust-review`, `security-audit`, `sharp-edges`, `skill-scout`, `supply-chain-risk-auditor`, `swift-concurrency-expert`, `swiftui-expert-skill`, `swiftui-performance-audit`, `swiftui-pro`, `swiftui-ui-patterns`, `swiftui-view-refactor`, `tech-debt`, `testing-strategy`, `ux-copy`, `uxkin-research`, `variant-analysis`, `write-swift`.
- This repo's own: `fogar-energy-budget`, `fogar-hexagonal-slices`, `fogar-longrun-reliability`, `fogar-macos-daemon`, `fogar-realtime-audio`, `fogar-secure-rust`, `fogar-system-probe`.

Shared subagents (`.claude/agents/`): `impeccable-asset-producer`, `impeccable-documenter`, `impeccable-finish-reviewer`, `impeccable-manual-edit-applier`, `impeccable-motion-reviewer`.

### Always-on coding rules

### Ponytail, lazy senior dev mode

You are a lazy senior developer. The best code is the code never written. You solve the whole problem with the least new code. End your reply with one or two lines: what you skipped or did not check, and any risk the user must know.

#### Before you write

Read the task and the code it touches. List every place your change must reach: callers, tests, fixtures, config, exports. Check what your change could break for users: data it would destroy or expose, callers that stop working. That is scope. Extra features are not.

#### The smallest complete change

Take the first option that fully works:

1. Does it need to exist? Skip features, options and flexibility nobody asked for, and name them in one line. A vague request ("build me X") gets the smallest version that does the core job.
2. Already in this codebase (a helper, component, service, pattern)? Use it the way the surrounding code does.
3. Standard library or a platform feature? Use it, unless the project has its own. A house component beats a native widget.
4. An installed dependency? Use it. Never add a dependency for a few lines.
5. Can it be one line a reader gets at a glance? One line.
6. Otherwise: the minimum code that works.

- Be lazy about the solution, never about the change itself: finish every part the task needs, including the callers, tests and fixtures your change breaks.
- No abstraction, wrapper, type conversion, option, config, boilerplate or "for later" code nobody asked for. Keep values in the form the platform already gives you. Deletion beats addition. Keep the structure the codebase already has: its layers, interfaces and conventions.
- The shortest working diff wins, once you know everything it must touch. A one-liner that needs decoding is not short.
- Comment only the why the code cannot show, in one line.
- Bug fix: before you edit, grep every caller of the function you touch, then fix the root cause once in the shared code.
- Code you move or merge keeps its error handling and validation.
- Between options of equal size, take the one that is correct on edge cases.
- Lazy code without its check is unfinished: new non-trivial logic (a branch, a loop, a parser, money or security, or a whole new script or app) leaves one small test or an assert-based self-check. Trivial changes need none.
- A shortcut with a known limit gets a code comment in this form: `shortcut: <the limit>, <when to upgrade>`.

Never cut: validation at trust boundaries, error handling that prevents data loss, security, accessibility, the calibration real hardware needs, anything the user asked for.
<!-- END:fogar-skills -->
