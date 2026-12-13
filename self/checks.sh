#!/usr/bin/env bash
# Self-host gate implementations (issue #11). node + bash only — no external
# linters — so the loop can validate harness changes in a bare environment.
# Invoked via self/gates.json, e.g. `bash self/checks.sh lint`.
#
#   build → every JSON config parses and each adapter has the required shape
#   lint  → `bash -n` every shell script + `node --check` every workflow
#   test  → build + lint, PLUS every .claude/scripts/*.test.sh smoke test
#           (cockpit.test.sh, log-event.test.sh, ...) — each is a standalone,
#           offline (no gh/network) script that exits non-zero on failure, so
#           new *.test.sh files are picked up automatically without touching
#           this file again.
set -uo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$root"
cmd="${1:?usage: checks.sh build|lint|test}"

json_parse() { node -e "JSON.parse(require('fs').readFileSync(process.argv[1],'utf8'))" "$1"; }

do_build() {
  local rc=0
  for f in .claude/gates.json self/gates.json .claude/settings.json .claude/.claude-plugin/plugin.json .claude/.claude-plugin/marketplace.json .claude/hooks/hooks.json; do
    if [ ! -f "$f" ]; then echo "build: missing $f"; rc=1; continue; fi
    if ! json_parse "$f" 2>/dev/null; then echo "build: invalid JSON — $f"; rc=1; fi
  done
  # each ADAPTER must have the shape the generic agents rely on
  node -e '
    for (const f of [".claude/gates.json", "self/gates.json"]) {
      const g = require(process.cwd() + "/" + f);
      if (!g.project || !Array.isArray(g.modules) || typeof g.gates !== "object") {
        console.error("build: bad adapter shape —", f); process.exit(1);
      }
    }
  ' || rc=1
  [ "$rc" -eq 0 ] && echo "build: JSON configs valid + adapters well-shaped"
  do_hooks_parity || rc=1
  do_template_hooks_no_duplicates || rc=1
  do_packaging_exclusion || rc=1
  return "$rc"
}

# do_packaging_exclusion (issue #138 review) — self-dev assets were moved from
# .claude/self/ to top-level self/ because the plugin installer does a
# verbatim recursive copy of the marketplace-sourced .claude/ directory with
# no exclusion mechanism (see PR #203's investigation): anything left under
# .claude/self/ ships to every consumer's plugin cache. This structurally
# asserts the invariant holds by checking FILE EXISTENCE only — fails the
# build if .claude/self/ (or anything under it) exists again, e.g. from a
# careless future edit that recreates the old path.
#
# Deliberately NOT a content/string check ("no tracked file mentions
# .claude/self/"): .github/workflows/gates.yml still legitimately carries a
# dangling .claude/self/gates.json reference (this session's git credential
# lacks GitHub `workflow` scope, so that file couldn't be updated in this PR
# — see the PR body's required owner follow-up). A string-based assertion
# would wrongly fail the build on that known, intentional exception.
do_packaging_exclusion() {
  if [ -e ".claude/self" ]; then
    echo "build: packaging-exclusion invariant violated — .claude/self/ exists (self-dev assets must live only under self/, never re-enter the shipped .claude/ tree)"
    find .claude/self -type f 2>/dev/null | sed 's/^/build:   /'
    return 1
  fi
  echo "build: packaging-exclusion OK — .claude/self/ does not exist"
  return 0
}

# do_hooks_parity (issue #140) — the repo-local .claude/settings.json (THIS
# repo's own self-hosted sessions, $CLAUDE_PROJECT_DIR paths) and the shipped
# .claude/hooks/hooks.json (what every consumer gets, ${CLAUDE_PLUGIN_ROOT}
# paths) hand-duplicate the same hook set under two different path prefixes.
# Nothing checked they stayed in sync, which is how a hook ended up
# reCode-only for weeks (empty cockpit workers panel in every consumer). This
# normalizes both files' `.hooks` into (event, matcher, command) triples —
# stripping the environment-specific path prefix so the two forms collapse to
# the same value — and fails on any divergence that isn't explicitly
# allowlisted as deliberately self-only.
#
# Scope caveat (issue #224 review): this check ONLY ever compares those two
# files. It does NOT look at .claude/skills/setup/templates/settings.json —
# the actual file a fresh consumer repo gets scaffolded as ITS
# .claude/settings.json — so a hook duplicated there against hooks.json
# passed this check undetected for months (the double-run regression issue
# #224 fixed). The ALLOWLIST below is scoped the same way: "self-only" here
# means "present in THIS repo's own settings.json, deliberately absent from
# hooks.json" — it says nothing about whether that same entry does or should
# appear in the consumer-facing template, which is a separate question
# answered by do_template_hooks_no_duplicates below.
#
# File paths are overridable via HOOKS_SETTINGS_FILE / HOOKS_PLUGIN_FILE so
# tests can point this at hermetic temp-dir fixtures instead of the real repo
# files.
do_hooks_parity() {
  local rc=0
  local settings_file="${HOOKS_SETTINGS_FILE:-.claude/settings.json}"
  local plugin_file="${HOOKS_PLUGIN_FILE:-.claude/hooks/hooks.json}"

  if [ ! -f "$settings_file" ]; then echo "build: hooks-parity — missing $settings_file"; return 1; fi
  if [ ! -f "$plugin_file" ]; then echo "build: hooks-parity — missing $plugin_file"; return 1; fi

  node -e '
    const fs = require("fs");
    const settingsFile = process.argv[1];
    const pluginFile = process.argv[2];

    // Deliberate self-only hooks: present in THIS repo'"'"'s own settings.json
    // (self-hosted sessions only) but intentionally absent from hooks.json
    // (what ships to every consumer). This allowlist says nothing about the
    // consumer-facing setup template (.claude/skills/setup/templates/
    // settings.json) — that file is checked separately, against the same
    // hooks.json, by do_template_hooks_no_duplicates below, and today it
    // carries no hooks at all (issue #224 dropped its whole `hooks` block,
    // including a log-worker-tool.sh entry that — before #224 — contradicted
    // this very allowlist'"'"'s "must never be added to hooks.json" reasoning by
    // shipping to consumers via the template instead).
    // Key format: "event|matcher|normalizedCommand".
    const ALLOWLIST = new Set([
      // log-worker-tool.sh mirrors a worker session'"'"'s tool calls into the
      // cockpit workers panel. That panel — and the whole notion of a
      // worker session to mirror — only exists in reCode'"'"'s own
      // self-hosted orchestration loop; consumer projects have no cockpit
      // worker-session view to feed, so this hook is deliberately
      // self-only and must never be added to hooks.json (nor, per #224, to
      // the consumer-facing setup template).
      "PostToolUse|Bash|Edit|Write|bash scripts/log-worker-tool.sh",
    ]);

    // Collapse the two environment-specific path prefixes
    // ($CLAUDE_PROJECT_DIR/.claude/... in settings.json, quoted, vs.
    // ${CLAUDE_PLUGIN_ROOT}/... in hooks.json, unquoted) down to the same
    // plugin-root-relative form, and drop any remaining quoting, so
    // "bash \"$CLAUDE_PROJECT_DIR/.claude/scripts/gate.sh\" lint" and
    // "bash ${CLAUDE_PLUGIN_ROOT}/scripts/gate.sh lint" both normalize to
    // "bash scripts/gate.sh lint".
    function normalizeCommand(cmd) {
      return cmd
        .replace(/"\$CLAUDE_PROJECT_DIR\/\.claude\//g, "")
        .replace(/\$CLAUDE_PROJECT_DIR\/\.claude\//g, "")
        .replace(/\$\{CLAUDE_PLUGIN_ROOT\}\//g, "")
        .replace(/"/g, "")
        .trim()
        .replace(/\s+/g, " ");
    }

    function triples(file) {
      const data = JSON.parse(fs.readFileSync(file, "utf8"));
      const hooksObj = data.hooks || {};
      const out = [];
      for (const [event, entries] of Object.entries(hooksObj)) {
        for (const entry of entries || []) {
          const matcher = entry.matcher || "";
          for (const h of entry.hooks || []) {
            const cmd = normalizeCommand(h.command || "");
            out.push({ event, matcher, cmd, key: `${event}|${matcher}|${cmd}` });
          }
        }
      }
      return out;
    }

    const settingsTriples = triples(settingsFile);
    const pluginTriples = triples(pluginFile);
    const settingsKeys = new Set(settingsTriples.map((t) => t.key));
    const pluginKeys = new Set(pluginTriples.map((t) => t.key));

    let failed = false;

    // In settings.json (self) but not hooks.json (consumers) — OK only if
    // explicitly allowlisted as deliberately self-only.
    for (const t of settingsTriples) {
      if (!pluginKeys.has(t.key) && !ALLOWLIST.has(t.key)) {
        console.error(
          `build: hooks-parity — event="${t.event}" matcher="${t.matcher}" cmd="${t.cmd}" ` +
          `present in ${settingsFile} but missing from ${pluginFile} (not in allowlist)`
        );
        failed = true;
      }
    }

    // In hooks.json (consumers) but not settings.json (self) — never
    // allowed: every hook shipped to consumers must also run self-hosted.
    for (const t of pluginTriples) {
      if (!settingsKeys.has(t.key)) {
        console.error(
          `build: hooks-parity — event="${t.event}" matcher="${t.matcher}" cmd="${t.cmd}" ` +
          `present in ${pluginFile} but missing from ${settingsFile}`
        );
        failed = true;
      }
    }

    if (failed) process.exit(1);
  ' "$settings_file" "$plugin_file" || rc=1

  [ "$rc" -eq 0 ] && echo "build: hooks parity OK — settings.json and hooks.json hook triples match (mod allowlist)"
  return "$rc"
}

# do_template_hooks_no_duplicates (issue #224) — the CONSUMER-FACING setup
# template .claude/skills/setup/templates/settings.json (what scaffold.sh
# writes as a fresh consumer's .claude/settings.json) used to hand-duplicate
# the SAME hook triples as .claude/hooks/hooks.json (shipped to every
# consumer whenever the plugin is enabled). Since the plugin must stay
# enabled for everyday sessions anyway (issue #134), both fired on every
# turn — every consumer gate ran twice, including a real race between two
# concurrent builds writing the same output tree (the reDeploy repro that
# opened #224).
#
# do_hooks_parity above never catches this: it only ever compares THIS
# repo's own self-hosted .claude/settings.json against hooks.json, never the
# template a consumer actually receives — that's exactly the blind spot
# issue #224 found. This check closes it structurally so the regression
# can't silently come back: it reuses the same normalize-and-diff approach
# (strip the environment-specific path prefix from each hook's command so
# "${CLAUDE_PLUGIN_ROOT:-$CLAUDE_PROJECT_DIR/.claude}/scripts/gate.sh lint"
# and "${CLAUDE_PLUGIN_ROOT}/scripts/gate.sh lint" collapse to the same
# value) and fails the build if ANY (event, matcher, command) triple in the
# template also exists in hooks.json. The template carrying no hooks at all
# (today's state, post-#224) or a hypothetical template-only hook that does
# NOT duplicate hooks.json both pass; only overlap fails.
#
# File paths are overridable via TEMPLATE_SETTINGS_FILE / HOOKS_PLUGIN_FILE
# (the latter is the same seam do_hooks_parity uses) so tests can point this
# at hermetic temp-dir fixtures instead of the real repo files.
do_template_hooks_no_duplicates() {
  local rc=0
  local template_file="${TEMPLATE_SETTINGS_FILE:-.claude/skills/setup/templates/settings.json}"
  local plugin_file="${HOOKS_PLUGIN_FILE:-.claude/hooks/hooks.json}"

  if [ ! -f "$template_file" ]; then echo "build: template-hooks-no-duplicates — missing $template_file"; return 1; fi
  if [ ! -f "$plugin_file" ]; then echo "build: template-hooks-no-duplicates — missing $plugin_file"; return 1; fi

  node -e '
    const fs = require("fs");
    const templateFile = process.argv[1];
    const pluginFile = process.argv[2];

    // Same normalization do_hooks_parity uses, extended to also collapse the
    // template'"'"'s own `${CLAUDE_PLUGIN_ROOT:-$CLAUDE_PROJECT_DIR/.claude}/`
    // fallback form (which neither settings.json nor hooks.json use) down to
    // the same plugin-root-relative value.
    function normalizeCommand(cmd) {
      return cmd
        .replace(/"\$\{CLAUDE_PLUGIN_ROOT:-\$CLAUDE_PROJECT_DIR\/\.claude\}\//g, "")
        .replace(/\$\{CLAUDE_PLUGIN_ROOT:-\$CLAUDE_PROJECT_DIR\/\.claude\}\//g, "")
        .replace(/"\$CLAUDE_PROJECT_DIR\/\.claude\//g, "")
        .replace(/\$CLAUDE_PROJECT_DIR\/\.claude\//g, "")
        .replace(/\$\{CLAUDE_PLUGIN_ROOT\}\//g, "")
        .replace(/"/g, "")
        .trim()
        .replace(/\s+/g, " ");
    }

    function triples(file) {
      const data = JSON.parse(fs.readFileSync(file, "utf8"));
      const hooksObj = data.hooks || {};
      const out = [];
      for (const [event, entries] of Object.entries(hooksObj)) {
        for (const entry of entries || []) {
          const matcher = entry.matcher || "";
          for (const h of entry.hooks || []) {
            const cmd = normalizeCommand(h.command || "");
            out.push({ event, matcher, cmd, key: `${event}|${matcher}|${cmd}` });
          }
        }
      }
      return out;
    }

    const templateTriples = triples(templateFile);
    const pluginKeys = new Set(triples(pluginFile).map((t) => t.key));

    let failed = false;
    for (const t of templateTriples) {
      if (pluginKeys.has(t.key)) {
        console.error(
          `build: template-hooks-no-duplicates — event="${t.event}" matcher="${t.matcher}" cmd="${t.cmd}" ` +
          `is present in both ${templateFile} and ${pluginFile} — every consumer scaffolded from this template ` +
          `would double-run it (issue #224)`
        );
        failed = true;
      }
    }

    if (failed) process.exit(1);
  ' "$template_file" "$plugin_file" || rc=1

  [ "$rc" -eq 0 ] && echo "build: template-hooks-no-duplicates OK — setup template carries no hook duplicating hooks.json"
  return "$rc"
}

do_lint() {
  local rc=0 f
  # .claude/skills/*/*.sh (scaffold.sh, sync.sh) and .claude/skills/*/templates/*.sh
  # (issue #102's arm-loop.sh template) are included so a syntax regression in the
  # setup/sync machinery or a scaffolded script template is caught here too, not just
  # .claude/scripts/*.sh and self/*.sh.
  for f in .claude/scripts/*.sh self/*.sh .claude/skills/*/*.sh .claude/skills/*/templates/*.sh; do
    [ -e "$f" ] || continue
    bash -n "$f" || { echo "lint: shell syntax error — $f"; rc=1; }
  done
  # Workflow files are a workflow-DSL: they mix ESM-only `export` syntax with
  # top-level `return`/`await`, so they're valid as neither plain CommonJS nor
  # plain ESM and `node --check` can't validate them directly. Instead, strip
  # the `export` keywords and wrap the body in an async IIFE (which makes
  # top-level `return`/`await` legal), then parse it with vm.Script — parsing
  # never executes the code, so undefined harness globals (agent, phase, log,
  # ...) don't matter, but real syntax errors still surface as SyntaxError.
  for f in .claude/workflows/*.js; do
    [ -e "$f" ] || continue
    node -e '
      const fs = require("fs");
      const vm = require("vm");
      const f = process.argv[1];
      let src = fs.readFileSync(f, "utf8");
      src = src.replace(/^\s*export\s+default\s+/gm, "").replace(/^\s*export\s+/gm, "");
      const wrapped = "(async () => {\n" + src + "\n})";
      try {
        new vm.Script(wrapped, { filename: f });
      } catch (e) {
        if (e instanceof SyntaxError) {
          console.error("lint: JS syntax error — " + f + ": " + e.message);
          process.exit(1);
        }
        throw e;
      }
    ' "$f" || rc=1
  done
  [ "$rc" -eq 0 ] && echo "lint: shell + workflow syntax OK"
  return "$rc"
}

do_test() {
  local rc=0 f
  for f in .claude/scripts/*.test.sh; do
    [ -e "$f" ] || continue
    echo "test: running $f"
    bash "$f" || { echo "test: FAILED — $f"; rc=1; }
  done
  return "$rc"
}

case "$cmd" in
  build) do_build ;;
  lint)  do_lint ;;
  test)  do_build && do_lint && do_test && echo "test: harness smoke OK" ;;
  *) echo "checks.sh: unknown check '$cmd' (build|lint|test)"; exit 2 ;;
esac
