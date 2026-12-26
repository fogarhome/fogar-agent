# ADR-0008: Supervised development and shared agent skills

Status: **ACCEPTED** (2026-12-03, Sito); its `agent-config` job is superseded by ADR-0009. Supersedes the hash lists, `ROOT_HASH` and frontmatter
rules of ADR-0007.

## Context
ADR-0007 assumed no human reviewed code, so it pinned every skill and agent by hash, staged them in
`agent-team/` and only allowed skills whose frontmatter had exactly `name` and `description`. That
blocked most of the skills the desktop app needs (Swift, SwiftUI, macOS UI, design and motion) and
every upstream skill whose frontmatter carries `allowed-tools`, `argument-hint`, `license`, ...

Development is now supervised: `main` only changes through pull requests, and a human merges each
one after review. The CI job `agent-config` stays red on any PR that touches the agent config, so
those merges are always deliberate.

## Decision
- Skills and agents live in `.claude/` (Claude Code) and `.agents/skills/` (OpenClaw, Codex and
  other Agent Skills hosts). Shared ones come from
  [fogarhome/fogar-skills](https://github.com/fogarhome/fogar-skills), where each third-party skill is
  security-audited and pinned to a commit before it is offered (`VETTING.md` there). This repo picks
  its sets in `.fogar-skills.json`; `.claude/fogar-skills.lock.json` records what is managed.
- Skills keep their upstream frontmatter. `agent-team/`, its hash lists, `ROOT_HASH`,
  `install_agent_team.sh`, `rehash_agent_team.sh` and `check_frontmatter.py` are removed.
- `scripts/check_vendored.sh` keeps only what would run by itself when someone opens the repo with an
  agent: no `hooks/`, `hooks.json`, `settings*.json` or `.mcp.json` anywhere, no symlinks or special
  files, and `.claude*` only at the root with `agents/`, `skills/` and `fogar-skills.lock.json`.

Amended 2026-12-26: `.claude/rules/*.md` is allowed too (it is text, like `CLAUDE.md`; nothing in it runs).
What each area needs lives there, and the per-role implementer agents are gone: the model that leads
chooses its subagents. Only the two reviewers stay, because their tools do not let them edit.

## Consequences
- What an agent may do is decided in review, not by a checker. Branch protection on `main`
  (pull request required, no force-push or deletion) is what keeps it that way.
- The weekly `fogar-skills sync` PR changes `.claude/`, so `agent-config` is red on it by design.
- The repo's own skills (`fogar-*`) are edited in `.claude/skills/` and mirrored to `.agents/skills/`
  by the sync.
