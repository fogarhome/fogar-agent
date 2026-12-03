---
name: skill-scout
description: Find agent skills that would help this repository, audit them for security, and propose them to fogarhome/fogar-skills. Use when asked "is there a skill for X", "find better skills for this repo", when a task keeps needing knowledge no installed skill covers, or during a repo-audit. Never installs anything directly.
argument-hint: "[need or stack, e.g. 'swiftui accessibility' | 'rust async'] "
---

# Skill scout

Third-party skills are instructions and scripts that run with the agent's permissions. Treat each
one like a new dependency: not trusted by default, not rejected by default. Audit, then decide.

**Never run `npx skills add`, copy a skill into `.claude/skills/`, or install a plugin.**
Skills reach a repo only through a merged PR in fogarhome/fogar-skills.

## 1. Define the need

One line: what job fails or is slow today without the skill, and in which repo/stack. Check the
skills already in `.claude/skills/` and the catalogue in fogar-skills (`sets.json`) first. If one
covers it, use that and stop.

## 2. Search

In order of trust:
1. Official sources of the stack (Apple/Swift community leaders, Vercel, Home Assistant core,
   Anthropic, Trail of Bits for security). Skills inside the framework's own repo rank highest.
2. Curated lists (e.g. twostraws/Swift-Agent-Skills, which itself warns that listing is not endorsement).
3. `npx skills find <query>` and skills.sh. Install counts can be inflated: they are a hint, not evidence.

Shortlist at most 3 candidates. For each note: repo, path, last commit date, licence, author.

## 3. Audit each candidate

Clone into an empty temp dir; never execute anything from it.

1. **Licence**: must allow redistribution (MIT, Apache-2.0, BSD, CC-BY(-SA)). No licence → reject.
2. **Static scan**: `python3 -I <fogar-skills>/scripts/vet.py <skill-dir>`. Read every HIGH hit and
   every script in context. Expected in security skills: examples of attacks. Not acceptable anywhere:
   hidden text, instructions to hide actions from the user, changes to agent settings/hooks/permissions,
   reading credentials, `curl | sh` the agent is told to run, unpinned remote instructions.
3. **Read SKILL.md fully** and skim references: does it do what it claims? Does it tell the agent to
   fetch and follow remote content at run time? (pinned + checksummed is fine; a live URL is not.)
4. **Scripts**: list what each one executes, reads, writes and contacts. Downloads must be pinned and
   verified (checksum or signature).
5. **Fit**: does it agree with this repo's `CLAUDE.md`/`AGENTS.md` and house skills? Note conflicts.
6. Run it once on a throwaway branch with a small real task; compare against not using it.

Use the `security-audit` skill's mindset for steps 2–4; `supply-chain-risk-auditor` helps for step 1.

## 4. Propose

Open a PR (or an issue if you cannot push) in fogarhome/fogar-skills that adds the source to
`sources.json` pinned to the audited commit, the skill to a set in `sets.json`, and an entry in
`VETTING.md` with: verdict (adopt / adopt with conditions / reject), what was checked, the HIGH
findings and why each is acceptable, and the date. Rejections are recorded too, so nobody re-audits
the same thing.
