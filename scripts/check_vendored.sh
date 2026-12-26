#!/usr/bin/env bash
# Hygiene of the agent configuration (ADR-0008, supersedes the hash lists and frontmatter rules of
# ADR-0007). Review now happens in supervised PRs merged by a human; this only blocks what would run
# on its own when someone opens the repo with an agent. Fails if:
#  - anything in the repo (hidden directories included) is executable agent configuration: a
#    `hooks/` dir, hooks.json, mcp.json / .mcp.json, settings*.json (case-insensitive);
#  - any symlink, FIFO, socket or device file exists anywhere in the repo;
#  - any `.claude*` file or directory exists anywhere except the root `.claude/`, and the root
#    `.claude/` holds anything but `agents/`, `skills/`, `rules/` (only .md: text, like CLAUDE.md) and
#    `fogar-skills.lock.json`.
set -uo pipefail
cd "$(dirname "$0")/.."
bad=0
say() { echo "FORBIDDEN: $*"; bad=1; }
PRUNE=( \( -path ./target -o -path ./.git \) -prune -o )

# --- 1. executable agent configuration anywhere (case-insensitive, hidden dirs included) --------
while IFS= read -r -d '' f; do say "$f"; done < <(find . "${PRUNE[@]}" \
  \( -iname '.mcp.json' -o -iname 'mcp.json' -o -iname 'hooks.json' -o -iname 'settings*.json' \
     -o \( -type d -iname hooks \) \) -print0)

# --- 2. no symlinks or special files anywhere ----------------------------------------------------
while IFS= read -r -d '' f; do say "symlink/special file $f (none are allowed in the repo)"; done \
  < <(find . "${PRUNE[@]}" ! -type f ! -type d -print0)
if git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
  while IFS= read -r f; do say "tracked symlink $f"; done < <(git ls-files -s | awk '$1=="120000"{print $4}')
  while IFS= read -r f; do say "tracked file under target/: $f"; done < <(git ls-files target)
fi

# --- 3. .claude* only at the root, and the root .claude/ only holds agents/, skills/, rules/ and the lock --
while IFS= read -r -d '' f; do say "agent configuration outside the root .claude/: $f"; done \
  < <(find . "${PRUNE[@]}" -iname '.claude*' ! -path ./.claude -print0)
if [ -e .claude ]; then
  while IFS= read -r -d '' f; do
    case "$f" in
      ./.claude/agents|./.claude/skills|./.claude/rules) [ -d "$f" ] || say "$f is not a directory";;
      ./.claude/fogar-skills.lock.json) [ -f "$f" ] || say "$f is not a file";;
      *) say "only agents/, skills/, rules/ and fogar-skills.lock.json may live in .claude/: $f";;
    esac
  done < <(find ./.claude -mindepth 1 -maxdepth 1 -print0)
  if [ -d .claude/rules ]; then
    while IFS= read -r -d '' f; do say "only .md files may live in .claude/rules/: $f"; done \
      < <(find ./.claude/rules -type f ! -name '*.md' -print0)
  fi
fi

[ "$bad" -eq 0 ] && echo "vendored hygiene: ok"
exit "$bad"
