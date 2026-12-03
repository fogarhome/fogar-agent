---
name: repo-audit
description: Full audit, critique and improvement pass over a Fogar repository — code, architecture, tests, security, tech debt and (if it has UI) design and accessibility. Use for "audit/review/critique this repo", "what should we improve", "health check", before a release, or when an autonomous loop needs its next batch of work. Orchestrates the other shared skills and produces one prioritised report.
argument-hint: "[scope: whole repo | path | since <ref>] [--issues]"
---

# Repo audit

One pass that answers: what is wrong, what is risky, and what to do next, in priority order.
It does not fix anything by itself. Fixes go in separate, small PRs after the report is read.

## 0. Scope and context

1. Read `CLAUDE.md`, `AGENTS.md`, `README`, and any `DESIGN.md`, `docs/` architecture notes and ADRs.
   These are the contract the code is judged against. Repo-specific skills in `.claude/skills/`
   (e.g. `fogar-*`) define house rules: load the ones that match what you audit.
2. Fix the scope: whole repo, one path, or `since <ref>` (`git diff --stat <ref>...HEAD`).
3. Run the repo's own mechanical gates first and record results verbatim (build, lint, type
   check, tests: whatever CI runs, from `.github/workflows/`). Red gates are findings by themselves
   and outrank opinion.

## 1. Lenses

Run each lens with its skill. If the work is large, give each lens to its own subagent with only
that skill loaded; do not load every skill into one context.

| Lens | Skill | Skip when |
|---|---|---|
| Correctness and code quality | `code-review` (on the scope's files, not only a diff) | never |
| Attack surface | `entry-point-analyzer` | tiny scope |
| Security | `security-audit` in focused mode + `sharp-edges`; `agentic-actions-auditor` on workflows that run AI agents; `supply-chain-risk-auditor` on dependency manifests | never |
| Stack review | the stack reviewer installed here (`rust-review`, `ha-review`, `swiftui-pro`, `vercel-react-best-practices`, `modern-python`) | no stack skill |
| Architecture vs. documented intent | `architecture` (evaluate mode) | tiny scope |
| Tests | `testing-strategy` (what can actually fail; gaps on risky paths) | never |
| Debt | `tech-debt` | never |
| UI quality | `impeccable` audit + critique, `design-critique` | no UI in scope |
| Accessibility | `accessibility-review` | no UI in scope |

## 2. Cross-examination

Before reporting, each lens's findings are challenged by another lens (security checks the
reviewer's "fine", the tester checks the architect's claims, design checks that fixes don't break
the UI). Run every security candidate through `fp-check` and, for each confirmed one, `variant-analysis`
to find its siblings. Drop findings that do not survive: no evidence, no `file:line`, or no concrete impact.
Mark disagreements that remain instead of hiding them.

## 3. Report

Write `docs/audits/YYYY-MM-DD-<scope>.md` (create the folder if needed) with:

1. **Verdict**: 3 lines. Overall health, the single biggest risk, the single best next move.
2. **Gates**: command → pass/fail.
3. **Findings**, sorted by priority:
   - `P0` broken, exploitable, or data-losing now
   - `P1` will bite soon (release blocker, missing test on a risky path, contract drift)
   - `P2` real but can wait (debt, polish, a11y below target)
   - `P3` taste and nits (list briefly, or leave out)

   Each finding: title · lens · `file:line` · evidence · impact · smallest fix · effort (S/M/L).
4. **Improvement plan**: the next 3–7 PR-sized tasks in order, each independently mergeable.
5. **Not checked**: what was out of scope or could not be run, so nobody assumes it was.

With `--issues`, also open one GitHub issue per P0/P1 finding (search existing issues first; link
the report). Never open issues for P2/P3 unless asked.

## Rules

- Evidence over opinion: quote the line, the command output, or the doc that is violated.
- Respect documented decisions. If you think one is wrong, say so once as an `architecture`
  finding; do not re-litigate it in every finding.
- No auto-fixes, no mass refactors, no dependency bumps inside an audit.
- Keep token use proportional: sample big directories, read excerpts, stop a lens once its
  findings stop changing the plan.
