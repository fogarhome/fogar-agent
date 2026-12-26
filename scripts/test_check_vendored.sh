#!/usr/bin/env bash
# Self-test for scripts/check_vendored.sh (ADR-0008): plants each forbidden configuration in a
# temporary copy of the repo's agent config and asserts the checker rejects it; the pristine copy
# must pass. Run by scripts/gates.sh.
set -uo pipefail
cd "$(dirname "$0")/.."
ROOT="$(pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/fogar-vendored-test.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
fail=0

fresh() { # -> path of a pristine copy (scripts + the installed agent config)
  local d="$WORK/case"
  rm -rf "$d"; mkdir -p "$d/docs"
  cp -R "$ROOT/scripts" "$d/"
  [ -d "$ROOT/.claude" ] && cp -R "$ROOT/.claude" "$d/"
  echo "$d"
}

expect() { # expect pass|fail "description" (runs the checker in $D)
  local want="$1" what="$2" out rc
  out="$("$D/scripts/check_vendored.sh" 2>&1)"; rc=$?
  if { [ "$want" = pass ] && [ $rc -ne 0 ]; } || { [ "$want" = fail ] && [ $rc -eq 0 ]; }; then
    echo "SELFTEST FAIL: expected $want: $what"; echo "$out" | sed 's/^/    /'; fail=1
  else
    echo "selftest ok ($want): $what${out:+ -> $(echo "$out" | head -1)}"
  fi
}

D="$(fresh)"; expect pass "pristine copy"
D="$(fresh)"; mkdir -p "$D/.claude/skills/x"; printf -- '---\nname: x\ndescription: y\nallowed-tools: Read\n---\n' > "$D/.claude/skills/x/SKILL.md"; expect pass "skill with upstream frontmatter (allowed since ADR-0008)"

# executable agent configuration
D="$(fresh)"; mkdir -p "$D/.claude/commands"; echo x > "$D/.claude/commands/deploy.md"; expect fail ".claude/commands/*"
D="$(fresh)"; mkdir -p "$D/docs/x"; echo '{}' > "$D/docs/x/hooks.json"; expect fail "hooks.json anywhere"
D="$(fresh)"; mkdir -p "$D/.claude/skills/x/hooks"; echo x > "$D/.claude/skills/x/hooks/run.sh"; expect fail "hooks/ dir inside a skill"
D="$(fresh)"; echo '{}' > "$D/docs/MCP.json"; expect fail "MCP.json (case-insensitive)"
D="$(fresh)"; echo '{}' > "$D/docs/.mcp.json"; expect fail ".mcp.json"
D="$(fresh)"; mkdir -p "$D/.claude"; echo '{}' > "$D/.claude/Settings.Local.JSON"; expect fail "settings*.json (case-insensitive)"
D="$(fresh)"; mkdir -p "$D/.hidden/deep"; echo '{}' > "$D/.hidden/deep/hooks.json"; expect fail "hooks.json inside a hidden directory"

# symlinks
D="$(fresh)"; ln -s /etc/passwd "$D/docs/innocent.md"; expect fail "symlink anywhere in the repo"
D="$(fresh)"; mkdir -p "$D/.claude/skills"; ln -s /tmp "$D/.claude/skills/evil"; expect fail "symlinked skill directory"

# .claude only at the root, with only agents/, skills/, rules/ and the lock
D="$(fresh)"; mkdir -p "$D/.claude/rules"; echo "text" > "$D/.claude/rules/r.md"; expect pass ".claude/rules/*.md"
D="$(fresh)"; mkdir -p "$D/.claude/rules"; echo x > "$D/.claude/rules/run.sh"; expect fail "non-.md file in .claude/rules/"
D="$(fresh)"; echo "x" > "$D/.claude/CLAUDE.md"; expect fail "file directly under .claude/"
D="$(fresh)"; mkdir -p "$D/sub/.claude/agents"; echo x > "$D/sub/.claude/agents/r.md"; expect fail "nested .claude/"
D="$(fresh)"; mkdir -p "$D/.claude-plugin"; echo '{}' > "$D/.claude-plugin/plugin.json"; expect fail ".claude-plugin/ at the root"
D="$(fresh)"; mkdir -p "$D/.hidden/.claude/skills/x"; echo x > "$D/.hidden/.claude/skills/x/SKILL.md"; expect fail ".claude inside a hidden directory"

[ "$fail" -eq 0 ] && echo "check_vendored self-test: ok"
exit "$fail"
