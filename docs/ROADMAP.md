<!-- GENERATED FILE — DO NOT EDIT BY HAND. -->
<!-- Source of truth: GitHub milestones/issues/PRs. Regenerate with `bash .claude/scripts/roadmap.sh --write`. -->

# Roadmap

> **Generated — do not hand-edit.** This file is produced by `.claude/scripts/roadmap.sh` from live
> GitHub metadata (open milestones, issues, PRs, and "Blocked by" edges parsed from issue bodies).
> The single source of truth is GitHub itself — change labels/milestones/issue bodies there, then
> re-run `bash .claude/scripts/roadmap.sh --write`. Manual edits here will be overwritten.

## Cockpit (frozen) (#2 · 12 open / 0 closed)

| Issue | Priority | State | Blocked by |
|---|---|---|---|
| [#133](https://github.com/robercano/reCode/issues/133) Cockpit: no consumer-facing entry point — plugin ships cockpit.sh but nothing can invoke it outside the self-hosted repo | 🔴 critical | open | — |
| [#206](https://github.com/robercano/reCode/issues/206) Cockpit v2 foundation: /api/state JSON snapshot + zero-dep client-rendered SPA shell | 🔴 critical | open | — |
| [#142](https://github.com/robercano/reCode/issues/142) Cockpit: loop-managed lifecycle — opt-in gates.json cockpit block, start/stop with arm/halt | 🟠 high | open | #133 |
| [#143](https://github.com/robercano/reCode/issues/143) Cockpit: per-project Cloudflare exposure — cockpit-expose skill (named tunnel, Access-gated DNS, loop-scoped unit) | 🟠 high | open | #142 |
| [#207](https://github.com/robercano/reCode/issues/207) Cockpit: release board — milestone-centric default view (burn-up, needs-you, in-flight, up-next, blocked, linked PRs) | 🟠 high | open | #206 |
| [#208](https://github.com/robercano/reCode/issues/208) Cockpit: interactive dependency graph — milestone DAG with live status coloring | 🟠 high | open | #206 |
| [#209](https://github.com/robercano/reCode/issues/209) Cockpit: model-routing editor — validated gates.json writes, auto-committed, loopback-only | 🟠 high | open | #206 |
| [#144](https://github.com/robercano/reCode/issues/144) Cockpit: defense-in-depth — validate Cf-Access-Jwt-Assertion at the origin when tunneled | 🟡 medium | open | #143 |
| [#145](https://github.com/robercano/reCode/issues/145) Docs: cockpit-exposure runbook — per-project tunnel, Access-gated DNS, multi-project conventions, WSL2 autostart | 🟡 medium | open | #143 |
| [#211](https://github.com/robercano/reCode/issues/211) Cockpit: group/filter issues by arbitrary label (deferred from v0.5.0) | 🟡 medium | open | #206 |
| [#190](https://github.com/robercano/reCode/issues/190) Release v0.4.0 — cockpit exposure GA across the family | ⚪ low | open | #133, #142, #143, #144, #145 |
| [#210](https://github.com/robercano/reCode/issues/210) Release v0.5.0 — cockpit as the main interface | ⚪ low | open | #206, #207, #208, #209 |

```mermaid
graph LR
  I133["#133 Cockpit: no consumer-facing entry point — plu..."] --> I142["#142 Cockpit: loop-managed lifecycle — opt-in gate..."]
  I142["#142 Cockpit: loop-managed lifecycle — opt-in gate..."] --> I143["#143 Cockpit: per-project Cloudflare exposure — co..."]
  I206["#206 Cockpit v2 foundation: /api/state JSON snapsh..."] --> I207["#207 Cockpit: release board — milestone-centric de..."]
  I206["#206 Cockpit v2 foundation: /api/state JSON snapsh..."] --> I208["#208 Cockpit: interactive dependency graph — miles..."]
  I206["#206 Cockpit v2 foundation: /api/state JSON snapsh..."] --> I209["#209 Cockpit: model-routing editor — validated gat..."]
  I143["#143 Cockpit: per-project Cloudflare exposure — co..."] --> I144["#144 Cockpit: defense-in-depth — validate Cf-Acces..."]
  I143["#143 Cockpit: per-project Cloudflare exposure — co..."] --> I145["#145 Docs: cockpit-exposure runbook — per-project ..."]
  I206["#206 Cockpit v2 foundation: /api/state JSON snapsh..."] --> I211["#211 Cockpit: group/filter issues by arbitrary lab..."]
  I133["#133 Cockpit: no consumer-facing entry point — plu..."] --> I190["#190 Release v0.4.0 — cockpit exposure GA across t..."]
  I142["#142 Cockpit: loop-managed lifecycle — opt-in gate..."] --> I190["#190 Release v0.4.0 — cockpit exposure GA across t..."]
  I143["#143 Cockpit: per-project Cloudflare exposure — co..."] --> I190["#190 Release v0.4.0 — cockpit exposure GA across t..."]
  I144["#144 Cockpit: defense-in-depth — validate Cf-Acces..."] --> I190["#190 Release v0.4.0 — cockpit exposure GA across t..."]
  I145["#145 Docs: cockpit-exposure runbook — per-project ..."] --> I190["#190 Release v0.4.0 — cockpit exposure GA across t..."]
  I206["#206 Cockpit v2 foundation: /api/state JSON snapsh..."] --> I210["#210 Release v0.5.0 — cockpit as the main interface"]
  I207["#207 Cockpit: release board — milestone-centric de..."] --> I210["#210 Release v0.5.0 — cockpit as the main interface"]
  I208["#208 Cockpit: interactive dependency graph — miles..."] --> I210["#210 Release v0.5.0 — cockpit as the main interface"]
  I209["#209 Cockpit: model-routing editor — validated gat..."] --> I210["#210 Release v0.5.0 — cockpit as the main interface"]
```

## Security — prompt-injection layers (#7 · 4 open / 0 closed)

| Issue | Priority | State | Blocked by |
|---|---|---|---|
| [#163](https://github.com/robercano/reCode/issues/163) feat(harness): wire sanitize-untrusted into all prompt entry points (issue #94 Layer 1 wiring) | — | open | — |
| [#164](https://github.com/robercano/reCode/issues/164) feat(harness): protected-paths merge guard + reviewer hard-reject, with self-adapter override (issue #94 Layer 2) | — | open | — |
| [#165](https://github.com/robercano/reCode/issues/165) feat(harness): pre-merge threat scan (secrets/URL-allowlist/encoded blobs) (issue #94 Layer 3) | — | open | — |
| [#166](https://github.com/robercano/reCode/issues/166) docs: bot-token blast-radius verification + HARDENING.md prompt-injection section (issue #94 Layer 4) | — | open | — |

## v0.3.1 — fixes (#4 · 5 open / 1 closed)

| Issue | Priority | State | Blocked by |
|---|---|---|---|
| [#227](https://github.com/robercano/reCode/issues/227) loop-daemon: driver units need a repo slug — multi-repo user cross-adopts drivers | 🟠 high | closed | — |
| [#247](https://github.com/robercano/reCode/issues/247) Hardened loop: bypassPermissions from project settings is ignored by current Claude Code — drivers run in Manual mode | 🟠 high | open | — |
| [#224](https://github.com/robercano/reCode/issues/224) Consumer repos double-run every hook: setup template and hooks.json both register lint/test_affected/guard-git-add | 🟡 medium | open | — |
| [#245](https://github.com/robercano/reCode/issues/245) self/checks.sh test red on main: loop-daemon scenarios 3/4b-4f and pr-feedback C | 🟡 medium | open | — |
| [#225](https://github.com/robercano/reCode/issues/225) Post-#134: shipped templates still assume a repo-local .claude/scripts/ that nothing populates (worktree.sh never lands; CI needs gate.sh) | — | open | — |
| [#231](https://github.com/robercano/reCode/issues/231) Feedback: gate.sh's pnpm lockfile-freshness preflight (moved after the empty-gate skip in #129) has no 'install' exemption, so on a fresh CI runner (no node_modules) it aborts 'gate.sh install' — the very step templates/action.yml runs to create node_modules. reDeFi carries the fix locally: guard with [ "$key" != "install" ] && [ -f "$root/pnpm-lock.yaml" ]. | — | open | — |

## v0.3.2 — local loop robustness (#5 · 6 open / 0 closed)

| Issue | Priority | State | Blocked by |
|---|---|---|---|
| [#200](https://github.com/robercano/reCode/issues/200) loop-census: all-blocked cycle fallback bypasses the blocking gate for a release issue with real (non-cyclic) open blockers | 🟠 high | open | — |
| [#246](https://github.com/robercano/reCode/issues/246) Loop: detect logged-out/expiring Claude auth for the agent user and notify the owner | 🟠 high | open | — |
| [#188](https://github.com/robercano/reCode/issues/188) census: emit main_behind_origin signal — stale local checkout silently starves the daemon | 🟡 medium | open | — |
| [#132](https://github.com/robercano/reCode/issues/132) Loop: post-arm canary driver — verify the spawn environment before advancing real issues | — | open | — |
| [#157](https://github.com/robercano/reCode/issues/157) loop: session-limit lockouts consume the per-issue attempt budget and falsely escalate to needs-human | — | open | — |
| [#170](https://github.com/robercano/reCode/issues/170) loop-census.sh: advance_ready eligibility ignores needs-human label, only matches feat/issue-N-* branches | — | open | — |

## v0.4.0 — hybrid runtime (#6 · 6 open / 0 closed)

| Issue | Priority | State | Blocked by |
|---|---|---|---|
| [#233](https://github.com/robercano/reCode/issues/233) Runtime selector per repo: gates.json runtime cloud\|local (+ per-issue runtime:local) | 🟠 high | open | — |
| [#234](https://github.com/robercano/reCode/issues/234) Cloud carrier: scheduled task with GitHub issues.labeled trigger runs feature-fanout | 🟠 high | open | — |
| [#235](https://github.com/robercano/reCode/issues/235) Cloud infra failure: label cloud-failed + needs-human, notify owner, owner decides move to runtime:local | 🟠 high | open | — |
| [#236](https://github.com/robercano/reCode/issues/236) Identity per repo: bot\|owner — bot-gh.sh falls back to owner gh in cloud runs | 🟠 high | open | — |
| [#243](https://github.com/robercano/reCode/issues/243) Scaffold .worktreeinclude for env files in worktrees | ⚪ low | open | — |
| [#192](https://github.com/robercano/reCode/issues/192) Split needs-human into two labels: routine 'needs-review' vs genuine 'needs-human' escalation | — | open | — |

## v0.5.0 — simplification (#3 · 7 open / 0 closed)

| Issue | Priority | State | Blocked by |
|---|---|---|---|
| [#237](https://github.com/robercano/reCode/issues/237) Replace merge-ready.sh merge logic with GitHub native auto-merge (supersedes #201) | 🟡 medium | open | — |
| [#238](https://github.com/robercano/reCode/issues/238) guard-git-add: rely on native worktree isolation + permissions.deny for blanket git add | 🟡 medium | open | — |
| [#239](https://github.com/robercano/reCode/issues/239) Observability via SubagentStart/SubagentStop hooks instead of agent-called log-event.sh | 🟡 medium | open | — |
| [#240](https://github.com/robercano/reCode/issues/240) Agent frontmatter: effort, maxTurns, memory: project | 🟡 medium | open | — |
| [#242](https://github.com/robercano/reCode/issues/242) Ship feature-fanout in the plugin's workflows/ dir instead of a scaffolded MANAGED copy | 🟡 medium | open | — |
| [#244](https://github.com/robercano/reCode/issues/244) Eval reCode vs no-plugin baseline with claude plugin eval | 🟡 medium | open | — |
| [#241](https://github.com/robercano/reCode/issues/241) Remove legacy session-scoped /orchestrator:pr-loop cron | ⚪ low | open | — |

## Feedback inbox

Open `feedback`-labeled issues not yet assigned a milestone (owner triage — see docs/USAGE.md's
"rollout & feedback companion" — turns into loop-eligible work once `planned` + a milestone land):

- [#214](https://github.com/robercano/reCode/issues/214) Rollout & feedback: v0.3.0

---
_Generated 2026-12-13T08:20:06.580Z · commit `486f99c`_
