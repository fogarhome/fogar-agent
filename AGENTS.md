# AGENTS.md

<!-- BEGIN:fogar-skills -->
## Agent skills (all AI agents)

This repo ships its own skills so every agent has them, whether or not they are installed
on the machine. The same skills are in two places, as real copies:

- `.agents/skills/<name>/SKILL.md`: read by OpenClaw, Codex and other Agent Skills hosts.
- `.claude/skills/<name>/SKILL.md`: read by Claude Code (invoke by name, e.g. `/code-review`).
- Any other agent: before a task that matches the table below, open that skill's `SKILL.md`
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
- **Writing or reviewing Swift tests** → swift-testing-pro (XCTest only for UI and snapshot tests)
- **Charts and data drawn in SwiftUI** → swift-charts-specialist
- **Tokens, passwords, keys or biometrics on Apple platforms** → keychain-cryptokit-specialist, then security-audit
- **Any code change (always on)** → Ponytail rules below: smallest complete change; ponytail-review on diffs, ponytail-audit / ponytail-debt for bloat
- **Writing anything in the repo (always on)** → English rule below: docs, comments, logs, errors, commits, PRs and issues in English; only i18n translations stay in other languages
- **Designing a new UI piece or a visible change to one** → design-flow: diverge into real prototypes, critique with fixed lenses, the human chooses in a review room, then distil and build
- **Building or reshaping UI** → impeccable (shape → craft → polish) with no-ui-slop; uxkin-research for real-app references; learn-taste to capture what the user likes
- **macOS app UI** → apple-design + macos-design-guidelines
- **Motion, transitions, gestures** → emil-design-eng for principles; animate / choreograph to build; review-animations and animation-performance to check; remove-animations for reduced motion
- **Critiquing or auditing existing UI** → impeccable critique/audit (its finish-reviewer agent did not see the build) + break-ui with worst-case data + accessibility-review; on motion add review-animations
- **Interface text, errors, empty states** → ux-copy
- **A task keeps needing knowledge no skill here covers** → skill-scout (finds and audits; never installs)

Use them in every development, review, audit, critique and improvement flow, not only when asked.
When a job needs several skills, split it across subagents with one role and its skill each,
and have them challenge each other's findings before reporting.

### Skills in this repo

| Skill | Origin | Use for |
|---|---|---|
| `accessibility-review` | shared | Run a WCAG 2.1 AA accessibility audit on a design or page. Trigger with "audit accessibility", "check a11y", "is this accessible?", or when reviewing a design for color contrast, keyboard navigation, touch target… |
| `agentic-actions-auditor` | shared | Audits GitHub Actions workflows for security vulnerabilities in AI agent integrations including Claude Code Action, Gemini CLI, OpenAI Codex, and GitHub AI Inference. Detects attack vectors where attacker-controlled… |
| `animate` | shared | Build an animation from scratch, making the decisions in the order that determines whether it feels right — should it animate at all, what purpose, which tool, which properties, which curve and duration, how it… |
| `animation-performance` | shared | Keep web animations inside the frame budget — animate composite-only properties, keep motion off the main thread when the page is busy, and find the cause when an animation drops frames. Use when an animation is… |
| `animation-vocabulary` | shared | Reverse-lookup glossary that turns a vague description of a web animation or motion effect into its exact term ("the bouncy thing when a popover opens" → Pop in; "the iOS rubber-band scroll" → Rubber-banding). Use… |
| `apple-design` | shared | Apple's approach to interface design and fluid, physical motion, translated for the web. Use when building or reviewing gesture-driven UI, spring animations, drag/swipe/sheet interactions, momentum and interruptible… |
| `architecture` | shared | Create or evaluate an architecture decision record (ADR). Use when choosing between technologies (e.g., Kafka vs SQS), documenting a design decision with trade-offs and consequences, reviewing a system design… |
| `break-ui` | shared | Try to break a piece of UI by feeding it worst-case data — long names, unbreakable emails, one-letter names, missing fields, huge counts, zero items, long labels, non-Latin text, emoji, extreme numbers — then render… |
| `cargo-fuzz` | shared | Sets up and runs cargo-fuzz, the standard fuzzing tool for Cargo-based Rust projects. Covers cargo fuzz init, the nightly toolchain requirement, fuzz_target! harnesses, Arbitrary-derived structured inputs, sanitizer… |
| `choreograph` | shared | Coordinate several elements that animate together — decide what moves, in what order, how much they overlap, and what stays still — so a group reads as one intentional motion instead of a pile of separate animations.… |
| `code-review` | shared | Review code changes for security, performance, and correctness. Trigger with a PR URL or diff, "review this before I merge", "is this code safe?", or when checking a change for N+1 queries, injection risks, missing… |
| `design-flow` | shared | The one flow for designing any Fogar interface (web panel, TV, Mac, phone), for a new piece or a visible change to an existing one. Diverge into real prototypes, critique them with fixed lenses (taste and anti-AI… |
| `differential-review` | shared | Performs security-focused differential review of code changes. Adapts analysis depth to codebase size, uses git blame for context, calculates blast radius by counting callers, checks test coverage of modified code,… |
| `emil-design-eng` | shared | Emil Kowalski's design-engineering philosophy for UI polish, component design, animation decisions, and the invisible details that make software feel great. Use when building or reviewing a UI component's… |
| `entry-point-analyzer` | shared | Analyzes smart contract codebases to identify state-changing entry points for security auditing. Detects externally callable functions that modify state, categorizes them by access level (public, admin,… |
| `find-animation-opportunities` | shared | Search a codebase or UI for places that don't animate but should, and reject everything that shouldn't. Read-only; it proposes motion with exact values, it does not implement it. Use when the user asks "what could be… |
| `fogar-energy-budget` | this repo | Energy, CPU-wakeup and memory budget rules for the fogar-agent long-running Rust daemon on Apple Silicon (MacBook Air M2, fanless), with Windows/Linux equivalents. Use when writing or reviewing anything that affects… |
| `fogar-hexagonal-slices` | this repo | Hexagonal architecture (ports & adapters) and vertical-slice delivery for the fogar-agent Rust workspace, a headless always-on cross-platform daemon (macOS first, then Windows/Linux). Use it when you create or change… |
| `fogar-longrun-reliability` | this repo | Long-running reliability rules for the fogar-agent async Rust daemon (tokio, macOS-first, later Windows/Linux). Use when writing or reviewing any code that spawns tasks, uses select!, channels, spawn_blocking,… |
| `fogar-macos-daemon` | this repo | How to build, package and run fogar-agent, the always-on headless Rust daemon, on macOS (fanless MacBook Air M2 first; Windows/Linux later), and keep it portable through hexagonal ports. Use when touching: launchd /… |
| `fogar-realtime-audio` | this repo | Real-time microphone capture, wake word, VAD, resampling, Opus encoding and audio streaming for fogar-agent, the always-on headless Rust daemon (macOS M2 first, Windows/Linux later, hexagonal ports & adapters). Use… |
| `fogar-secure-rust` | this repo | Security checklist for writing and reviewing the fogar-agent Rust daemon (always-on, macOS first; mic + screen capture, gateway WebSocket, local UI Unix socket, SSH, stored secrets, small unsafe FFI adapters). Use… |
| `fogar-system-probe` | this repo | Design and implement fogar-agent's optional system-monitoring module in Rust — cheap system probing (CPU ticks, memory pressure, swap, thermal, battery/AC, Low Power Mode, user idle/fullscreen/call signals,… |
| `fp-check` | shared | Systematically verifies suspected security bugs to eliminate false positives, producing a TRUE POSITIVE or FALSE POSITIVE verdict with documented evidence for each. Use when asked whether a specific finding is real,… |
| `gestures` | shared | Build drag, swipe, and sheet interactions that track the finger 1:1 and stay interruptible. Use when building or fixing anything the user drags, swipes, flings, holds, or dismisses with a gesture — drawers, sheets,… |
| `impeccable` | shared | Use to design, redesign, critique, audit, polish or animate a frontend: websites, landing pages, dashboards, app UI, components, native iOS/Android screens, or a design system (DESIGN.md). |
| `improve-animations` | shared | Survey a codebase's animation and motion code as a senior motion advisor, then produce a prioritized audit and self-contained implementation plans for other agents (or cheaper models) to execute. Read-only on source… |
| `keychain-cryptokit-specialist` | shared | Best practices for storing secrets and doing cryptography on Apple platforms: Keychain Services (SecItem), CryptoKit and LocalAuthentication, on iOS, iPadOS, macOS, tvOS, watchOS and visionOS. Consult when writing,… |
| `learn-taste` | shared | Turn a session's design corrections into rules, with their why, in DESIGN.md, a project skill, or a lint check. |
| `macos-design-guidelines` | shared | Apple Human Interface Guidelines for Mac. Use when building macOS apps with SwiftUI or AppKit, implementing menu bars, toolbars, window management, or keyboard shortcuts. Triggers on tasks involving Mac UI, desktop… |
| `mutation-testing` | shared | Configures mewt or muton campaigns, analyzes surviving mutants, and investigates bugs exposed by testing gaps. Use when setting up mutation testing, reviewing campaign results, identifying equivalent mutants, or… |
| `no-ui-slop` | shared | Build UI that fits the product instead of generic AI defaults. Use whenever building, designing, redesigning, restyling, polishing or reviewing screens, pages, components, flows or design systems, including requests… |
| `ponytail` | shared | Lazy senior dev mode: the smallest change that fully solves the task, and a reply a busy human understands in one read. Use on any coding task (writing, fixing, refactoring, reviewing, choosing dependencies) and when… |
| `ponytail-audit` | shared | Quality audit of a whole repo: bugs, security holes, what breaks under real load, risky code without tests, slow paths, and what to delete, merge or split. Ranked, each finding explained in plain English. One-shot… |
| `ponytail-debt` | shared | List every `shortcut:` comment (and older `ponytail:` ones) as a debt ledger. One-shot report, changes nothing. Use for "ponytail debt", "what did ponytail defer", "list the shortcuts", /ponytail-debt. |
| `ponytail-gain` | shared | Show ponytail's measured savings (code, cost, speed) from the benchmark. One-shot display. Use for /ponytail-gain, "what does ponytail save", "ponytail impact". |
| `ponytail-help` | shared | Quick reference for ponytail levels, skills and commands. One-shot display. Use for /ponytail-help, "ponytail help", "how do I use ponytail". |
| `ponytail-review` | shared | Quality review of a change: is the logic right, is it safe, does it hold under real load, is risky code tested, is it fast enough, and is every line needed. Reads the connected code, not only the diff. Each finding… |
| `property-based-testing` | shared | Writes, reviews, and debugs property-based tests — Hypothesis, fast-check, proptest, jqwik, rapid, and Echidna or Medusa for Solidity invariants. Use whenever tests should cover a whole input domain instead of a… |
| `remove-animations` | shared | Find the animations an interface doesn't need and remove them — motion on keyboard actions, high-frequency surfaces, functional data, and decoration with no purpose — then clean up what they leave behind. Edits code,… |
| `repo-audit` | shared | Full audit, critique and improvement pass over a Fogar repository — code, architecture, tests, security, tech debt and (if it has UI) design and accessibility. Use for "audit/review/critique this repo", "what should… |
| `review-animations` | shared | Reviews animation and motion code against a high craft bar derived from Emil Kowalski's design engineering philosophy. Default to flagging; approval is earned. |
| `rust-review` | shared | Performs comprehensive Rust security review for safe/unsafe boundary issues, memory safety in unsafe blocks, concurrency hazards, panic-induced DoS, FFI safety, and async runtime mistakes. Use when auditing Rust… |
| `security-audit` | shared | Security guidance and vulnerability review for codebases, APIs, services, CLI tools, libraries, and daemons. Use for security questions, focused reviews, vulnerability research, security audits, or pen tests. Run the… |
| `sharp-edges` | shared | Identifies error-prone APIs, dangerous configurations, and footgun designs that enable security mistakes. Use when reviewing API designs, configuration schemas, cryptographic library ergonomics, or evaluating whether… |
| `skill-scout` | shared | Find agent skills that would help this repository, audit them for security, and propose them to fogarhome/fogar-skills. Use when asked "is there a skill for X", "find better skills for this repo", when a task keeps… |
| `supply-chain-risk-auditor` | shared | Audits a project's dependencies for supply-chain risk: version-matched advisories for direct dependencies and the full lockfile tree, abandoned or archived upstreams, npm publisher concentration, and install-time… |
| `swift-charts-specialist` | shared | Best practices for Swift Charts on iOS, iPadOS, macOS, watchOS, tvOS and visionOS. Consult when writing, reviewing or debugging code that imports Charts, or when an app shows line, bar, area, point, rule, rectangle… |
| `swift-concurrency-expert` | shared | Swift Concurrency review and remediation for Swift 6.2+. Use when asked to review Swift Concurrency usage, improve concurrency compliance, or fix Swift concurrency compiler errors in a feature or file. Concrete… |
| `swift-testing-pro` | shared | Writes, reviews, and improves Swift Testing code using modern APIs and best practices. Use when reading, writing, or reviewing projects that use Swift Testing. |
| `swiftui-expert-skill` | shared | Use when writing, reviewing, or refactoring SwiftUI code for iOS or macOS, including state and `@Observable` data flow, view composition, resizable layouts, safe areas, display scale, performance, lists, environment,… |
| `swiftui-performance-audit` | shared | Audit and improve SwiftUI runtime performance from code review and architecture. Use for requests to diagnose slow rendering, janky scrolling, high CPU/memory usage, excessive view updates, or layout thrash in… |
| `swiftui-pro` | shared | Comprehensively reviews SwiftUI code for best practices on modern APIs, maintainability, and performance. Use when reading, writing, or reviewing SwiftUI projects. |
| `swiftui-ui-patterns` | shared | Best practices and example-driven guidance for building SwiftUI views and components, including navigation hierarchies, custom view modifiers, and responsive layouts with stacks and grids. Use when creating or… |
| `swiftui-view-refactor` | shared | Refactor and review SwiftUI view files with strong defaults for small dedicated subviews, MV-over-MVVM data flow, stable view trees, explicit dependency injection, and correct Observation usage. Use when cleaning up… |
| `tech-debt` | shared | Identify, categorize, and prioritize technical debt. Trigger with "tech debt", "technical debt audit", "what should we refactor", "code health", or when the user asks about code quality, refactoring priorities, or… |
| `testing-strategy` | shared | Design test strategies and test plans. Trigger with "how should we test", "test strategy for", "write tests for", "test plan", "what tests do we need", or when the user needs help with testing approaches, coverage,… |
| `ux-copy` | shared | Write or review UX copy — microcopy, error messages, empty states, CTAs. Trigger with "write copy for", "what should this button say?", "review this error message", or when naming a CTA, wording a confirmation… |
| `uxkin-research` | shared | Research how real products handle a screen, flow or visual style before designing it. Use when the person asks how other apps do something, wants UI inspiration or comparable apps, needs examples of a flow… |
| `variant-analysis` | shared | Hunts for the other instances of a bug already found — the variants of one root cause across a codebase. Use immediately after a vulnerability, logic bug, or bad pattern turns up in a specific file and the question… |
| `write-swift` | shared | How to write modern Swift well — modeling with value types, Swift 6 data-race safety and approachable concurrency (@concurrent, main-actor-by-default, actors, task groups), protocols and generics (some vs any), API… |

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

### English only

Everything written in a fogarhome repository is in English:

- README, `docs/`, CHANGELOG, AGENTS.md / CLAUDE.md and any other documentation.
- Code comments, docstrings, log messages and error messages.
- Commit messages, branch names, pull request and issue titles and bodies, review comments.

The only exception is end-user text that goes through translation (i18n): the source strings are English and other languages, such as `translations/es.json` or the `es` locale of a website, stay as translations. When you touch existing text in another language, write the new or changed part in English.
<!-- END:fogar-skills -->
