# ADR-0009: fogarhome standard: one required check, no agent-config job, shared release

Status: **ACCEPTED** (2026-12-06, Sito). Supersedes the `agent-config` CI job of ADR-0007/0008.

## Context
ADR-0008 kept the `agent-config` job red on any PR touching agent config, so a human merge was the
acknowledgement. That was the only brake while agents could merge on their own. Today fogar-agent
works like every other fogarhome repo: only org owners have write access (collaborators work from
forks), every PR is reviewed and merged by an owner, and the `main` ruleset is managed for all repos
from `fogarhome/.github` (`scripts/fogar-repos.sh`).

## Decision
- The `agent-config` job is removed. The old repo ruleset "Checks obligatorios para auto-merge" goes
  with it; the org `main` ruleset (PR required, no force-push or deletion) replaces it.
- `ci.yml` ends in an aggregate job `test` that needs every other job, including the real-gateway E2E
  (`e2e-gateway.yml`, now called from `ci.yml`; it still runs daily against the latest gateway).
  `test` is the only required check.
- Releases use the shared fogarhome workflow: semantic-release from conventional commits, version in
  `[workspace.package]` and `Cargo.lock`, and the Linux `fogar-agentd` binary with `SHA256SUMS` and a
  provenance attestation. The signed macOS app is not released until there is a signing identity.

## Consequences
- The weekly `fogar-skills sync` PR is no longer red by design.
- `scripts/check_vendored.sh` (inside `linux-gates`) still blocks hooks, settings and symlinks in the
  agent config.
