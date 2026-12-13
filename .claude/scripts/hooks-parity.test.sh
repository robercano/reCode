#!/usr/bin/env bash
# hooks-parity.test.sh — offline smoke test for the hooks-parity checks
# (issue #140's `do_hooks_parity`, and issue #224's
# `do_template_hooks_no_duplicates`) in self/checks.sh, both run as part of
# `do_build` (and therefore under `gate.sh build`/`gate.sh test`).
#
# Asserts (do_hooks_parity, issue #140):
#   1. Born-green: the check PASSES against the real repo's
#      .claude/settings.json / .claude/hooks/hooks.json, with
#      log-worker-tool.sh's deliberate self-only entry allowlisted.
#   2. Fail-on-divergence: feeding the check a synthetic hooks.json missing
#      a non-allowlisted settings.json hook makes it fail (non-zero).
#   3. Fail-on-divergence (other direction): feeding the check a synthetic
#      hooks.json with an extra hook absent from settings.json also fails.
#
# Asserts (do_template_hooks_no_duplicates, issue #224 — the setup template
# is the file a fresh consumer repo actually receives as its
# .claude/settings.json, and do_hooks_parity above never looks at it):
#   5. Born-green: the check PASSES against the real repo's
#      .claude/skills/setup/templates/settings.json (no `hooks` block at
#      all, post-#224) / .claude/hooks/hooks.json.
#   6. Fail-on-duplicate: a synthetic template carrying a hook whose
#      normalized (event, matcher, command) triple also exists in hooks.json
#      makes the build fail — this is exactly the double-run regression
#      issue #224 fixed, caught structurally so it can't silently reappear.
#   7. Sanity: a synthetic template whose hook does NOT overlap hooks.json
#      passes (a template-only hook is not inherently wrong; only overlap
#      is).
#
# Uses the HOOKS_SETTINGS_FILE / HOOKS_PLUGIN_FILE / TEMPLATE_SETTINGS_FILE
# env-var seams in checks.sh to point at hermetic temp-dir fixtures instead
# of mutating real repo files. No gh/network. Exit 0 on success, non-zero if
# any assertion fails. Runnable bare:
#   bash .claude/scripts/hooks-parity.test.sh
set -uo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
repo_root="$(cd "$script_dir/../.." && pwd)"
checks_sh="$repo_root/self/checks.sh"

work="$(mktemp -d "${TMPDIR:-/tmp}/hooks-parity-test.XXXXXX")"
trap 'rm -rf "$work"' EXIT

fail=0
ok=0
check() {
  local desc="$1"; shift
  if "$@"; then
    ok=$((ok + 1))
    echo "ok - $desc"
  else
    fail=1
    echo "FAIL - $desc"
  fi
}
check_output() {
  # $1 = desc, $2 = haystack, $3 = needle (grep -F)
  local desc="$1" haystack="$2" needle="$3"
  if printf '%s' "$haystack" | grep -qF -- "$needle"; then
    ok=$((ok + 1))
    echo "ok - $desc"
  else
    fail=1
    echo "FAIL - $desc (expected to find: $needle)"
  fi
}

# ---------------------------------------------------------------------------
# 1. Born-green: real repo files pass as-is.
# ---------------------------------------------------------------------------
out1="$(bash "$checks_sh" build 2>&1)"
rc1=$?
check "check passes on the real repo settings.json/hooks.json (born-green)" test "$rc1" -eq 0
check_output "born-green output includes do_hooks_parity's OK line" "$out1" \
  "build: hooks parity OK"
check_output "born-green output includes do_template_hooks_no_duplicates's OK line" "$out1" \
  "build: template-hooks-no-duplicates OK"

# ---------------------------------------------------------------------------
# 2. Synthetic divergence: settings.json has a non-allowlisted hook that
#    hooks.json lacks -> the check must fail.
# ---------------------------------------------------------------------------
missing_dir="$work/missing-from-plugin"
mkdir -p "$missing_dir"
settings_missing="$missing_dir/settings.json"
plugin_missing="$missing_dir/hooks.json"

node -e '
  const fs = require("fs");
  fs.writeFileSync(process.argv[1], JSON.stringify({
    hooks: {
      PreToolUse: [
        { matcher: "Bash", hooks: [{ type: "command", command: "python3 \"$CLAUDE_PROJECT_DIR/.claude/scripts/guard-git-add.py\"" }] },
      ],
      PostToolUse: [
        // Non-allowlisted, self-only-in-this-fixture hook: no counterpart
        // in hooks.json below, and NOT in the real ALLOWLIST -> must fail.
        { matcher: "Edit|Write", hooks: [{ type: "command", command: "bash \"$CLAUDE_PROJECT_DIR/.claude/scripts/totally-new-hook.sh\"" }] },
      ],
    },
  }, null, 2));
' "$settings_missing"

node -e '
  const fs = require("fs");
  fs.writeFileSync(process.argv[1], JSON.stringify({
    hooks: {
      PreToolUse: [
        { matcher: "Bash", hooks: [{ type: "command", command: "python3 ${CLAUDE_PLUGIN_ROOT}/scripts/guard-git-add.py" }] },
      ],
    },
  }, null, 2));
' "$plugin_missing"

HOOKS_SETTINGS_FILE="$settings_missing" HOOKS_PLUGIN_FILE="$plugin_missing" \
  bash "$checks_sh" build >/dev/null 2>&1
check "check FAILS when settings.json has a non-allowlisted hook absent from hooks.json" \
  [ "$?" -ne 0 ]

# ---------------------------------------------------------------------------
# 3. Synthetic divergence, other direction: hooks.json has a hook absent
#    from settings.json -> the check must fail (consumers can never get a
#    hook the self-hosted repo itself doesn't run).
# ---------------------------------------------------------------------------
extra_dir="$work/extra-in-plugin"
mkdir -p "$extra_dir"
settings_extra="$extra_dir/settings.json"
plugin_extra="$extra_dir/hooks.json"

node -e '
  const fs = require("fs");
  fs.writeFileSync(process.argv[1], JSON.stringify({
    hooks: {
      PreToolUse: [
        { matcher: "Bash", hooks: [{ type: "command", command: "python3 \"$CLAUDE_PROJECT_DIR/.claude/scripts/guard-git-add.py\"" }] },
      ],
    },
  }, null, 2));
' "$settings_extra"

node -e '
  const fs = require("fs");
  fs.writeFileSync(process.argv[1], JSON.stringify({
    hooks: {
      PreToolUse: [
        { matcher: "Bash", hooks: [{ type: "command", command: "python3 ${CLAUDE_PLUGIN_ROOT}/scripts/guard-git-add.py" }] },
      ],
      PostToolUse: [
        { matcher: "Edit|Write", hooks: [{ type: "command", command: "bash ${CLAUDE_PLUGIN_ROOT}/scripts/only-in-consumers.sh" }] },
      ],
    },
  }, null, 2));
' "$plugin_extra"

HOOKS_SETTINGS_FILE="$settings_extra" HOOKS_PLUGIN_FILE="$plugin_extra" \
  bash "$checks_sh" build >/dev/null 2>&1
check "check FAILS when hooks.json has a hook absent from settings.json" \
  [ "$?" -ne 0 ]

# ---------------------------------------------------------------------------
# 4. Sanity: a matching pair with no allowlist needed passes.
# ---------------------------------------------------------------------------
matching_dir="$work/matching"
mkdir -p "$matching_dir"
settings_matching="$matching_dir/settings.json"
plugin_matching="$matching_dir/hooks.json"

node -e '
  const fs = require("fs");
  fs.writeFileSync(process.argv[1], JSON.stringify({
    hooks: {
      PreToolUse: [
        { matcher: "Bash", hooks: [{ type: "command", command: "python3 \"$CLAUDE_PROJECT_DIR/.claude/scripts/guard-git-add.py\"" }] },
      ],
      Stop: [
        { hooks: [{ type: "command", command: "bash \"$CLAUDE_PROJECT_DIR/.claude/scripts/gate.sh\" test_affected" }] },
      ],
    },
  }, null, 2));
' "$settings_matching"

node -e '
  const fs = require("fs");
  fs.writeFileSync(process.argv[1], JSON.stringify({
    hooks: {
      PreToolUse: [
        { matcher: "Bash", hooks: [{ type: "command", command: "python3 ${CLAUDE_PLUGIN_ROOT}/scripts/guard-git-add.py" }] },
      ],
      Stop: [
        { hooks: [{ type: "command", command: "bash ${CLAUDE_PLUGIN_ROOT}/scripts/gate.sh test_affected" }] },
      ],
    },
  }, null, 2));
' "$plugin_matching"

check "check passes on a synthetic matching pair (no allowlist needed)" \
  bash -c 'HOOKS_SETTINGS_FILE="$1" HOOKS_PLUGIN_FILE="$2" bash "$3" build' \
  _ "$settings_matching" "$plugin_matching" "$checks_sh"

# ---------------------------------------------------------------------------
# 5. Born-green (do_template_hooks_no_duplicates, issue #224): the real
#    setup template carries no `hooks` block at all, so it trivially has no
#    hook duplicating the real hooks.json. Already asserted via scenario 1's
#    output checks above; nothing further to pin here beyond that born-green
#    run, which exercises the DEFAULT TEMPLATE_SETTINGS_FILE/HOOKS_PLUGIN_FILE
#    paths (the real repo files), not a fixture.
# ---------------------------------------------------------------------------

# ---------------------------------------------------------------------------
# 6. Fail-on-duplicate: a synthetic consumer template carries a hook whose
#    normalized triple also exists in hooks.json (here, re-using scenario 4's
#    matching settings_matching/plugin_matching pair so do_hooks_parity
#    itself stays green and any failure is attributable to
#    do_template_hooks_no_duplicates alone) -> the build must fail, and the
#    failure message must name the offending template + the issue.
# ---------------------------------------------------------------------------
dup_dir="$work/template-duplicate"
mkdir -p "$dup_dir"
template_dup="$dup_dir/settings.json"

node -e '
  const fs = require("fs");
  fs.writeFileSync(process.argv[1], JSON.stringify({
    hooks: {
      PreToolUse: [
        // Same (event, matcher, normalized command) triple as
        // plugin_matching'"'"'s PreToolUse guard-git-add hook above, just
        // wearing the template'"'"'s own fallback path-prefix form.
        { matcher: "Bash", hooks: [{ type: "command", command: "python3 \"${CLAUDE_PLUGIN_ROOT:-$CLAUDE_PROJECT_DIR/.claude}/scripts/guard-git-add.py\"" }] },
      ],
    },
  }, null, 2));
' "$template_dup"

out6="$(HOOKS_SETTINGS_FILE="$settings_matching" HOOKS_PLUGIN_FILE="$plugin_matching" \
  TEMPLATE_SETTINGS_FILE="$template_dup" bash "$checks_sh" build 2>&1)"
rc6=$?
check "check FAILS when the template duplicates a hooks.json triple" test "$rc6" -ne 0
check_output "failure names the offending event/matcher/cmd + issue #224" "$out6" \
  "template-hooks-no-duplicates — event=\"PreToolUse\" matcher=\"Bash\""
check_output "failure cites issue #224" "$out6" "issue #224"

# ---------------------------------------------------------------------------
# 7. Sanity: a synthetic template whose hook does NOT overlap hooks.json
#    passes (a template-only hook is fine; only overlap is the problem).
# ---------------------------------------------------------------------------
nodup_dir="$work/template-no-duplicate"
mkdir -p "$nodup_dir"
template_nodup="$nodup_dir/settings.json"

node -e '
  const fs = require("fs");
  fs.writeFileSync(process.argv[1], JSON.stringify({
    hooks: {
      PostToolUse: [
        { matcher: "Bash|Edit|Write", hooks: [{ type: "command", command: "bash \"${CLAUDE_PLUGIN_ROOT:-$CLAUDE_PROJECT_DIR/.claude}/scripts/totally-template-only.sh\"" }] },
      ],
    },
  }, null, 2));
' "$template_nodup"

check "check passes when the template's hook does not duplicate hooks.json" \
  bash -c 'HOOKS_SETTINGS_FILE="$1" HOOKS_PLUGIN_FILE="$2" TEMPLATE_SETTINGS_FILE="$3" bash "$4" build' \
  _ "$settings_matching" "$plugin_matching" "$template_nodup" "$checks_sh"

echo ""
if [ "$fail" -eq 0 ]; then
  echo "hooks-parity.test.sh: PASS ($ok checks)"
  exit 0
else
  echo "hooks-parity.test.sh: FAIL (see FAIL lines above)"
  exit 1
fi
