#!/usr/bin/env bash
# loop-daemon.test.sh — offline smoke test for loop-daemon.sh (issue #102).
#
# Two kinds of checks:
#   (A) PURE UNIT checks — `source` the REAL loop-daemon.sh directly into
#       this test's own shell (never `main`, thanks to its BASH_SOURCE guard)
#       and call cadence_to_sleep_seconds / ledger_line directly. Sourcing
#       has zero side effects (no mkdir, no network, no forever loop), so
#       this is safe against the real repo tree.
#   (B) INTEGRATION checks — build a throwaway fixture `.claude/scripts/`
#       (mirroring loop-tick.test.sh's convention) containing the REAL
#       loop-daemon.sh + resolve-roots.sh next to a FAKE loop-event.sh, and
#       fake `claude`/`setsid`/`timeout` stubs prepended onto PATH, then run
#       loop-daemon.sh as a real subprocess with LOOP_DAEMON_MAX_ITERATIONS=1
#       so `main` runs exactly one iteration and exits (instead of forever).
#
# Exit 0 on success, non-zero if any assertion fails. Runnable bare:
#   bash .claude/scripts/loop-daemon.test.sh
set -uo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
loop_daemon_src="$script_dir/loop-daemon.sh"
resolve_roots_src="$script_dir/resolve-roots.sh"

work="$(mktemp -d "${TMPDIR:-/tmp}/loop-daemon-test.XXXXXX")"
trap 'rm -rf "$work"' EXIT

# --- curated PATH for the sandboxed daemon subprocess (issue #119) ----------
# Every "no systemd-run stub installed" scenario below relies on `command -v
# systemd-run` genuinely failing to exercise the FALLBACK (setsid+timeout)
# spawn path — but the real host this test runs on may well have a genuine
# (if non-functional, no user bus) systemd-run/systemctl sitting in /usr/bin,
# which a plain `PATH=".../bin:/usr/bin:/bin"` would still resolve. Build a
# curated bin/ that symlinks in ONLY the standard utilities loop-daemon.sh +
# resolve-roots.sh actually need from the real /usr/bin:/bin, deliberately
# EXCLUDING systemd-run/systemctl — a scenario that wants the systemd path
# stubs one of those itself into its OWN fixture bin/ (which sits earlier on
# PATH and so shadows this curated dir).
curated_bin="$work/curated-bin"
mkdir -p "$curated_bin"
for tool in bash sh cat sed awk grep head tail tr wc mkdir mktemp rm date printf \
  kill git sleep basename dirname cut sort uniq env true false touch; do
  real="$(command -v "$tool" 2>/dev/null || true)"
  [ -n "$real" ] && ln -sf "$real" "$curated_bin/$tool"
done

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

# =============================================================================
# (A) Pure unit checks: source the real script, call its functions directly.
# =============================================================================
# shellcheck source=loop-daemon.sh
. "$loop_daemon_src"

# --- cadence -> sleep seconds mapping ---------------------------------------
s_fast="$(cadence_to_sleep_seconds 'open_prs=0
feedback_prs=0
cadence=FAST cron=* * * * *')"
check "cadence FAST -> 60s" [ "$s_fast" = "60" ]

s_watch="$(cadence_to_sleep_seconds 'open_prs=1
cadence=WATCH cron=*/5 * * * *')"
check "cadence WATCH -> 300s" [ "$s_watch" = "300" ]

s_idle="$(cadence_to_sleep_seconds 'open_prs=0
planned_issues=0
cadence=IDLE cron=*/15 * * * *')"
check "cadence IDLE -> 900s" [ "$s_idle" = "900" ]

s_missing="$(cadence_to_sleep_seconds 'some garbage output with no cadence line at all')"
check "no cadence line -> fallback 300s" [ "$s_missing" = "300" ]

s_env_override="$(LOOP_DAEMON_SLEEP_FAST=5 cadence_to_sleep_seconds 'cadence=FAST cron=* * * * *')"
check "cadence FAST honors LOOP_DAEMON_SLEEP_FAST override" [ "$s_env_override" = "5" ]

# --- ledger line format ------------------------------------------------------
line1="$(ledger_line 12345 sess-abc 'advance issue=42' '2026-07-09T00:00:00Z' 'result=exit rc=0')"
check "ledger line: exact format with all fields" [ "$line1" = "pid=12345 session=sess-abc verdict=advance issue=42 ts=2026-07-09T00:00:00Z result=exit rc=0" ]

line2="$(ledger_line 999 '' 'feedback pr=7' '2026-07-09T01:00:00Z')"
check "ledger line: empty session_id prints 'unknown'" [ "$line2" = "pid=999 session=unknown verdict=feedback pr=7 ts=2026-07-09T01:00:00Z" ]

line3="$(ledger_line 111 sess-x 'advance issue=1' '2026-07-09T02:00:00Z' 'result=timeout rc=124')"
check "ledger line: timeout result recorded verbatim" [ "$line3" = "pid=111 session=sess-x verdict=advance issue=1 ts=2026-07-09T02:00:00Z result=timeout rc=124" ]

# --- classify_debris (issue #111 pt 2): pure git, fully isolated fixture ----
# classify_debris uses $2 (worktree_dir) AS the git repo context whenever it's
# a real directory, so these checks build their own throwaway repo + worktrees
# (under $work, cleaned up by the top-level trap) and never touch the REAL
# project's own git state (the sourced $root is the real repo root, but is
# never reached here because $2 is always given).
cd_repo="$work/classify-repo"
mkdir -p "$cd_repo"
git -C "$cd_repo" init -q -b main
git -C "$cd_repo" config user.email test@example.com
git -C "$cd_repo" config user.name test
git -C "$cd_repo" commit -q --allow-empty -m init

# empty: branch off main, zero extra commits, worktree clean.
git -C "$cd_repo" branch feat/issue-1-a main
cd_wt_empty="$work/classify-wt-empty"
git -C "$cd_repo" worktree add -q "$cd_wt_empty" feat/issue-1-a
s_empty="$(classify_debris feat/issue-1-a "$cd_wt_empty")"
check "classify_debris: no commits ahead + clean worktree -> empty" [ "$s_empty" = "empty" ]

# publishable: one commit ahead of main, worktree clean.
cd_wt_pub="$work/classify-wt-pub"
git -C "$cd_repo" worktree add -q -b feat/issue-2-a "$cd_wt_pub" main
( cd "$cd_wt_pub" && echo hi > f.txt && git add f.txt && git -c user.email=test@example.com -c user.name=test commit -q -m work )
s_pub="$(classify_debris feat/issue-2-a "$cd_wt_pub")"
check "classify_debris: commits ahead + clean worktree -> publishable" [ "$s_pub" = "publishable" ]

# half-done: one commit ahead of main, worktree DIRTY (uncommitted changes).
cd_wt_half="$work/classify-wt-half"
git -C "$cd_repo" worktree add -q -b feat/issue-3-a "$cd_wt_half" main
( cd "$cd_wt_half" && echo hi > f.txt && git add f.txt && git -c user.email=test@example.com -c user.name=test commit -q -m work && echo more >> f.txt )
s_half="$(classify_debris feat/issue-3-a "$cd_wt_half")"
check "classify_debris: commits ahead + dirty worktree -> half-done" [ "$s_half" = "half-done" ]

# half-done (variant): zero commits ahead but worktree DIRTY (uncommitted-only
# work — never even committed) still counts as resumable, not empty.
cd_wt_dirty0="$work/classify-wt-dirty0"
git -C "$cd_repo" branch feat/issue-4-a main
git -C "$cd_repo" worktree add -q "$cd_wt_dirty0" feat/issue-4-a
echo untracked > "$cd_wt_dirty0/untracked.txt"
s_dirty0="$(classify_debris feat/issue-4-a "$cd_wt_dirty0")"
check "classify_debris: no commits ahead but dirty worktree -> half-done (not empty)" [ "$s_dirty0" = "half-done" ]

# absent: branch simply doesn't exist in that repo.
s_absent="$(classify_debris feat/issue-999-nope "$cd_wt_empty")"
check "classify_debris: nonexistent branch -> absent" [ "$s_absent" = "absent" ]

# --- verify_and_classify_post_exit: pure pass-through cases (no bot-gh.sh call) ---
# These never reach the bot-gh.sh query at all (guarded before it), so they're
# safe pure-unit checks even though the sourced $script_dir/$root point at the
# REAL project — no network, no git mutation.
vp_feedback="$(verify_and_classify_post_exit 'feedback pr=9' 0 'result=exit rc=0')"
check "verify_and_classify_post_exit: non-advance verdict passes extra through unchanged" [ "$vp_feedback" = "result=exit rc=0" ]

vp_timeout="$(verify_and_classify_post_exit 'advance issue=5' 124 'result=timeout rc=124')"
check "verify_and_classify_post_exit: timeout rc=124 passes extra through unchanged" [ "$vp_timeout" = "result=timeout rc=124" ]

vp_spawnerr="$(verify_and_classify_post_exit 'advance issue=5' 127 'result=spawn-error rc=127')"
check "verify_and_classify_post_exit: spawn-error rc=127 passes extra through unchanged" [ "$vp_spawnerr" = "result=spawn-error rc=127" ]

vp_cifix="$(verify_and_classify_post_exit 'ci-fix pr=23' 0 'result=exit rc=0')"
check "verify_and_classify_post_exit: ci-fix verdict passes extra through unchanged (issue #96 -- no fresh branch/worktree to classify)" [ "$vp_cifix" = "result=exit rc=0" ]

vp_commentfix="$(verify_and_classify_post_exit 'comment-fix pr=23' 0 'result=exit rc=0')"
check "verify_and_classify_post_exit: comment-fix verdict passes extra through unchanged (issue #96 part 2 -- no fresh branch/worktree to classify)" [ "$vp_commentfix" = "result=exit rc=0" ]

vp_rebase="$(verify_and_classify_post_exit 'rebase pr=23' 0 'result=exit rc=0')"
check "verify_and_classify_post_exit: rebase verdict passes extra through unchanged (issue #96 part 3 -- no fresh branch/worktree to classify)" [ "$vp_rebase" = "result=exit rc=0" ]

vp_resume="$(verify_and_classify_post_exit 'resume issue=42' 0 'result=exit rc=0')"
check "verify_and_classify_post_exit: resume verdict passes extra through unchanged (issue #98/#154 -- branch PREDATES this run and may hold real work, never classify it as debris)" [ "$vp_resume" = "result=exit rc=0" ]

# --- driver_unit_name / verdict_from_unit_name (issue #119 pt 1; issue #96;
# issue #96 part 2; issue #96 part 3; issue #227 pt repo slug; issue #227
# review, second pass: DOUBLE hyphen slug/shape separator) ------------------
# ci-fix, comment-fix, and rebase EACH get their OWN distinct unit name
# (neither reuses the feedback shape pr-loop-driver-<slug>--pr<N>) so a feedback
# driver, a comment-fix driver, a ci-fix driver, and a rebase driver on the
# SAME PR number can never collide in naming or reattach -- and the reverse
# mapping must be an exact inverse. $repo_slug is whatever the sourced
# loop-daemon.sh derived from THIS real repo root (basename, lowercased,
# sanitized) -- these checks use it verbatim rather than hardcoding a slug,
# since the real value depends on where this worktree/checkout happens to
# live. The slug/shape separator is a DOUBLE hyphen ("--"), not a single one.
un_advance="$(driver_unit_name 'advance issue=42')"
check "driver_unit_name: advance issue=42 -> pr-loop-driver-<slug>--issue42" [ "$un_advance" = "pr-loop-driver-$repo_slug--issue42" ]
un_feedback="$(driver_unit_name 'feedback pr=9')"
check "driver_unit_name: feedback pr=9 -> pr-loop-driver-<slug>--pr9" [ "$un_feedback" = "pr-loop-driver-$repo_slug--pr9" ]
un_cifix="$(driver_unit_name 'ci-fix pr=9')"
check "driver_unit_name: ci-fix pr=9 -> pr-loop-driver-<slug>--cifix-pr9 (distinct from feedback's same PR number)" [ "$un_cifix" = "pr-loop-driver-$repo_slug--cifix-pr9" ]
check "driver_unit_name: ci-fix and feedback unit names for the SAME PR number never collide" bash -c '[ "$1" != "$2" ]' _ "$un_cifix" "$un_feedback"
un_commentfix="$(driver_unit_name 'comment-fix pr=9')"
check "driver_unit_name: comment-fix pr=9 -> pr-loop-driver-<slug>--commentfix-pr9 (distinct from feedback's and ci-fix's same PR number)" [ "$un_commentfix" = "pr-loop-driver-$repo_slug--commentfix-pr9" ]
check "driver_unit_name: comment-fix, ci-fix, and feedback unit names for the SAME PR number never collide" bash -c '[ "$1" != "$2" ] && [ "$1" != "$3" ] && [ "$2" != "$3" ]' _ "$un_commentfix" "$un_cifix" "$un_feedback"
un_rebase="$(driver_unit_name 'rebase pr=9')"
check "driver_unit_name: rebase pr=9 -> pr-loop-driver-<slug>--rebase-pr9 (distinct from feedback's/ci-fix's/comment-fix's same PR number)" [ "$un_rebase" = "pr-loop-driver-$repo_slug--rebase-pr9" ]
check "driver_unit_name: rebase, comment-fix, ci-fix, and feedback unit names for the SAME PR number never collide" bash -c '
  [ "$1" != "$2" ] && [ "$1" != "$3" ] && [ "$1" != "$4" ] &&
  [ "$2" != "$3" ] && [ "$2" != "$4" ] && [ "$3" != "$4" ]
' _ "$un_rebase" "$un_commentfix" "$un_cifix" "$un_feedback"
un_resume="$(driver_unit_name 'resume issue=42')"
check "driver_unit_name: resume issue=42 -> pr-loop-driver-<slug>--resume-issue42 (distinct from advance's SAME issue number, issue #98/#154)" [ "$un_resume" = "pr-loop-driver-$repo_slug--resume-issue42" ]
check "driver_unit_name: resume and advance unit names for the SAME issue number never collide" bash -c '[ "$1" != "$2" ]' _ "$un_resume" "$un_advance"

vun_advance="$(verdict_from_unit_name "pr-loop-driver-$repo_slug--issue42.service")"
check "verdict_from_unit_name: pr-loop-driver-<slug>--issue42.service -> advance issue=42 (exact inverse)" [ "$vun_advance" = "advance issue=42" ]
vun_feedback="$(verdict_from_unit_name "pr-loop-driver-$repo_slug--pr9.service")"
check "verdict_from_unit_name: pr-loop-driver-<slug>--pr9.service -> feedback pr=9 (exact inverse)" [ "$vun_feedback" = "feedback pr=9" ]
vun_cifix="$(verdict_from_unit_name "pr-loop-driver-$repo_slug--cifix-pr9.service")"
check "verdict_from_unit_name: pr-loop-driver-<slug>--cifix-pr9.service -> ci-fix pr=9 (exact inverse)" [ "$vun_cifix" = "ci-fix pr=9" ]
vun_commentfix="$(verdict_from_unit_name "pr-loop-driver-$repo_slug--commentfix-pr9.service")"
check "verdict_from_unit_name: pr-loop-driver-<slug>--commentfix-pr9.service -> comment-fix pr=9 (exact inverse)" [ "$vun_commentfix" = "comment-fix pr=9" ]
vun_rebase="$(verdict_from_unit_name "pr-loop-driver-$repo_slug--rebase-pr9.service")"
check "verdict_from_unit_name: pr-loop-driver-<slug>--rebase-pr9.service -> rebase pr=9 (exact inverse)" [ "$vun_rebase" = "rebase pr=9" ]
vun_resume="$(verdict_from_unit_name "pr-loop-driver-$repo_slug--resume-issue42.service")"
check "verdict_from_unit_name: pr-loop-driver-<slug>--resume-issue42.service -> resume issue=42 (exact inverse, issue #98/#154)" [ "$vun_resume" = "resume issue=42" ]
check "verdict_from_unit_name: pr-loop-driver-<slug>--resume-issue42.service is NEVER mistaken for an advance verdict" bash -c '[ "$1" != "$2" ]' _ "$vun_resume" "$vun_advance"

# --- issue #227: verdict_from_unit_name rejects a FOREIGN repo's slug ------
# A unit carrying some OTHER repo's slug must never be mistaken for one of
# ours, even when its shape after ITS OWN prefix looks textbook-valid.
vun_foreign="$(verdict_from_unit_name 'pr-loop-driver-some-other-repo--issue42.service')"
check "verdict_from_unit_name: a unit NOT carrying this repo's own slug prefix prints nothing (not mistaken for ours)" [ -z "$vun_foreign" ]

# --- issue #232 review finding: verdict_from_unit_name rejects a FOREIGN
# repo's slug even when that foreign slug simply EXTENDS our own slug as a
# literal byte-prefix (e.g. our slug "my" vs a foreign repo slugged
# "my-proj") -- a bare "starts with our own prefix" check would wrongly
# accept these (the remainder happens to start with a shape keyword like
# "pr" or "issue" too); the strict all-digit remainder validation is what
# correctly rejects them instead of misparsing a bogus verdict like
# "feedback pr=oj-issue5". These use the OLD single-hyphen shape deliberately
# (as if a buggy/legacy sibling produced them) to prove the digit-validation
# alone was already a second line of defense even before the double-hyphen
# fix -- see the NEW double-hyphen collision tests further below for the
# actual defect this fix addresses.
saved_repo_slug_overlap="$repo_slug"

repo_slug="my"
vun_overlap_my="$(verdict_from_unit_name 'pr-loop-driver-my-proj-issue5.service')"
check "verdict_from_unit_name: slug 'my' vs foreign 'pr-loop-driver-my-proj-issue5' -> empty (prefix-overlap, not feedback pr=oj-issue5)" [ -z "$vun_overlap_my" ]

repo_slug="foo"
vun_overlap_foo="$(verdict_from_unit_name 'pr-loop-driver-foo-issues-pr3.service')"
check "verdict_from_unit_name: slug 'foo' vs foreign 'pr-loop-driver-foo-issues-pr3' -> empty (prefix-overlap via the issue* shape)" [ -z "$vun_overlap_foo" ]

repo_slug="a"
vun_overlap_a1="$(verdict_from_unit_name 'pr-loop-driver-a-b-issue5.service')"
check "verdict_from_unit_name: slug 'a' vs foreign 'pr-loop-driver-a-b-issue5' -> empty (prefix-overlap, foreign repo 'a-b')" [ -z "$vun_overlap_a1" ]
vun_overlap_a2="$(verdict_from_unit_name 'pr-loop-driver-a-pr-issue5.service')"
check "verdict_from_unit_name: slug 'a' vs foreign 'pr-loop-driver-a-pr-issue5' -> empty (prefix-overlap via the bare pr* shape)" [ -z "$vun_overlap_a2" ]

# --- issue #227 review, second pass: the REAL collision defect a single
# hyphen separator could not avoid, now fixed by the double hyphen. Our own
# slug is "a", so our own prefix is "pr-loop-driver-a--". A foreign repo
# slugged "a-rebase" running a plain "feedback pr=5" driver produces
# "pr-loop-driver-a-rebase--pr5" -- under the OLD single-hyphen scheme this
# was BYTE-IDENTICAL to our own "rebase pr=5" unit name
# ("pr-loop-driver-a-rebase-pr5"); under the double-hyphen fix the two names
# are no longer even the same STRING (ours is
# "pr-loop-driver-a--rebase-pr5"), so there is nothing left to disambiguate --
# the foreign unit doesn't even carry our own "pr-loop-driver-a--" prefix.
# Same shape for the "a-resume"+issue and "a-cifix"+pr collisions the review
# called out by name.
vun_collide_rebase="$(verdict_from_unit_name 'pr-loop-driver-a-rebase--pr5.service')"
check "verdict_from_unit_name: slug 'a' vs foreign 'pr-loop-driver-a-rebase--pr5' (repo 'a-rebase', feedback pr=5) -> empty, never mistaken for our own rebase pr=5" [ -z "$vun_collide_rebase" ]
vun_collide_resume="$(verdict_from_unit_name 'pr-loop-driver-a-resume--issue5.service')"
check "verdict_from_unit_name: slug 'a' vs foreign 'pr-loop-driver-a-resume--issue5' (repo 'a-resume', advance issue=5) -> empty, never mistaken for our own resume issue=5" [ -z "$vun_collide_resume" ]
vun_collide_cifix="$(verdict_from_unit_name 'pr-loop-driver-a-cifix--pr7.service')"
check "verdict_from_unit_name: slug 'a' vs foreign 'pr-loop-driver-a-cifix--pr7' (repo 'a-cifix', feedback pr=7) -> empty, never mistaken for our own ci-fix pr=7" [ -z "$vun_collide_cifix" ]
# And the round-trip proof: OUR OWN rebase/resume/cifix units for the SAME
# numbers are each a DIFFERENT string from the foreign ones above (no
# collision left at all, not just "not misparsed").
un_collide_rebase="$(driver_unit_name 'rebase pr=5')"
check "driver_unit_name: our own rebase pr=5 (pr-loop-driver-a--rebase-pr5) is a DIFFERENT string from foreign 'pr-loop-driver-a-rebase--pr5'" bash -c '[ "$1" != "$2" ]' _ "$un_collide_rebase" "pr-loop-driver-a-rebase--pr5"
un_collide_resume="$(driver_unit_name 'resume issue=5')"
check "driver_unit_name: our own resume issue=5 (pr-loop-driver-a--resume-issue5) is a DIFFERENT string from foreign 'pr-loop-driver-a-resume--issue5'" bash -c '[ "$1" != "$2" ]' _ "$un_collide_resume" "pr-loop-driver-a-resume--issue5"
un_collide_cifix="$(driver_unit_name 'ci-fix pr=7')"
check "driver_unit_name: our own ci-fix pr=7 (pr-loop-driver-a--cifix-pr7) is a DIFFERENT string from foreign 'pr-loop-driver-a-cifix--pr7'" bash -c '[ "$1" != "$2" ]' _ "$un_collide_cifix" "pr-loop-driver-a-cifix--pr7"

repo_slug="$saved_repo_slug_overlap"

# --- issue #227: hyphenated slugs parse via prefix-stripping, not splitting
# on hyphens. Temporarily override the sourced $repo_slug to exercise a slug
# that itself contains a hyphen (e.g. a repo dir named "my-cool-repo") --
# driver_unit_name/verdict_from_unit_name must still round-trip exactly, and
# a unit for a DIFFERENT (also hyphenated) slug must still be rejected.
saved_repo_slug="$repo_slug"
repo_slug="my-cool-repo"
un_hyphen="$(driver_unit_name 'ci-fix pr=77')"
check "driver_unit_name: hyphenated slug produces pr-loop-driver-my-cool-repo--cifix-pr77" [ "$un_hyphen" = "pr-loop-driver-my-cool-repo--cifix-pr77" ]
vun_hyphen="$(verdict_from_unit_name "$un_hyphen.service")"
check "verdict_from_unit_name: hyphenated slug round-trips to ci-fix pr=77 (prefix-stripped, not hyphen-split)" [ "$vun_hyphen" = "ci-fix pr=77" ]
vun_hyphen_foreign="$(verdict_from_unit_name 'pr-loop-driver-my-other-repo--cifix-pr77.service')"
check "verdict_from_unit_name: a DIFFERENT hyphenated slug is still rejected as foreign" [ -z "$vun_hyphen_foreign" ]
repo_slug="$saved_repo_slug"

# --- verdict_from_legacy_unit_name (issue #227 migration): old-style
# unslugged units parse exactly like the pre-#227 verdict_from_unit_name did.
vlun_advance="$(verdict_from_legacy_unit_name 'pr-loop-driver-issue42.service')"
check "verdict_from_legacy_unit_name: pr-loop-driver-issue42.service -> advance issue=42" [ "$vlun_advance" = "advance issue=42" ]
vlun_feedback="$(verdict_from_legacy_unit_name 'pr-loop-driver-pr9.service')"
check "verdict_from_legacy_unit_name: pr-loop-driver-pr9.service -> feedback pr=9" [ "$vlun_feedback" = "feedback pr=9" ]
vlun_cifix="$(verdict_from_legacy_unit_name 'pr-loop-driver-cifix-pr9.service')"
check "verdict_from_legacy_unit_name: pr-loop-driver-cifix-pr9.service -> ci-fix pr=9" [ "$vlun_cifix" = "ci-fix pr=9" ]
vlun_resume="$(verdict_from_legacy_unit_name 'pr-loop-driver-resume-issue42.service')"
check "verdict_from_legacy_unit_name: pr-loop-driver-resume-issue42.service -> resume issue=42" [ "$vlun_resume" = "resume issue=42" ]
# A different repo's SLUGGED unit whose slug happens to start with a
# colliding literal (e.g. "prod" vs the legacy "pr<N>" shape) must NOT be
# mistaken for legacy -- the digit-only validation on the remainder is what
# rejects it ("od-issue99" is not all-digits).
vlun_not_legacy="$(verdict_from_legacy_unit_name 'pr-loop-driver-prod-issue99.service')"
check "verdict_from_legacy_unit_name: a foreign SLUGGED unit (slug 'prod') is NOT mistaken for legacy" [ -z "$vlun_not_legacy" ]
vlun_garbage="$(verdict_from_legacy_unit_name 'pr-loop-driver-unknown.service')"
check "verdict_from_legacy_unit_name: a non-numeric remainder is rejected" [ -z "$vlun_garbage" ]

# =============================================================================
# (B) Integration checks: real subprocess, fake loop-event.sh + fake claude.
# =============================================================================
new_fixture() {
  # $1=name $2=fake loop-event.sh body (full script text) -> prints fixture root
  local name="$1" body="$2"
  local dir="$work/$name"
  mkdir -p "$dir/.claude/scripts" "$dir/.claude/state" "$dir/bin"
  cp "$loop_daemon_src" "$dir/.claude/scripts/loop-daemon.sh"
  cp "$resolve_roots_src" "$dir/.claude/scripts/resolve-roots.sh"
  printf '%s\n' "$body" > "$dir/.claude/scripts/loop-event.sh"
  chmod +x "$dir/.claude/scripts"/*.sh
  printf '%s\n' "$dir"
}

fake_bin() {
  # $1=fixture root $2=binary name $3=script body -> installs bin/$2 on that fixture's PATH dir
  local dir="$1" name="$2" body="$3"
  printf '%s\n' "$body" > "$dir/bin/$name"
  chmod +x "$dir/bin/$name"
}

fake_bot_gh() {
  # $1=fixture root $2=script body -> installs a fake .claude/scripts/bot-gh.sh,
  # since verify_and_classify_post_exit always calls "$script_dir/bot-gh.sh" as
  # an explicit path (mirroring every OTHER script in this repo's bot-gh.sh
  # policy), never a bare `bot-gh.sh` resolved off PATH like fake_bin's targets.
  local dir="$1" body="$2"
  printf '%s\n' "$body" > "$dir/.claude/scripts/bot-gh.sh"
  chmod +x "$dir/.claude/scripts/bot-gh.sh"
}

run_daemon_once() {
  # $1=fixture root; runs loop-daemon.sh for exactly one iteration. NVM_DIR
  # points inside the fixture (nothing there) so ensure_claude_on_path's nvm
  # fallback can never resolve the HOST's ~/.nvm — otherwise scenarios without
  # a claude stub pass on a dev box with nvm but fail on CI runners without it.
  # PATH uses $curated_bin (not a bare /usr/bin:/bin) so a scenario with no
  # systemd-run/systemctl stub of its own genuinely sees them as ABSENT
  # (issue #119's fallback contract), regardless of what the real host has.
  ( cd "$1" && PATH="$1/bin:$curated_bin" NVM_DIR="$1/no-such-nvm" LOOP_DAEMON_MAX_ITERATIONS=1 LOOP_DAEMON_SLEEP_FAST=0 LOOP_DAEMON_SLEEP_WATCH=0 LOOP_DAEMON_SLEEP_IDLE=0 LOOP_DAEMON_SLEEP_FALLBACK=0 bash .claude/scripts/loop-daemon.sh )
}

run_daemon_once_env() {
  # $1=fixture root; remaining args are NAME=VALUE pairs exported IN ADDITION
  # to run_daemon_once's baseline env (used by the systemd-path scenarios to
  # set LOOP_DRIVER_TIMEOUT and exercise RuntimeMaxSec passthrough).
  local dir="$1"; shift
  ( cd "$dir" && env "$@" PATH="$dir/bin:$curated_bin" NVM_DIR="$dir/no-such-nvm" LOOP_DAEMON_MAX_ITERATIONS=1 LOOP_DAEMON_SLEEP_FAST=0 LOOP_DAEMON_SLEEP_WATCH=0 LOOP_DAEMON_SLEEP_IDLE=0 LOOP_DAEMON_SLEEP_FALLBACK=0 bash .claude/scripts/loop-daemon.sh )
}

run_daemon_once_stripped_path() {
  # $1=fixture root $2=NVM_DIR to expose; like run_daemon_once but with a PATH
  # that has NEITHER node NOR claude (mirroring pr-loop.service's minimal
  # systemd PATH before issue #107's baked-PATH fix), to exercise main()'s
  # startup ensure_claude_on_path nvm fallback instead of the fixture's own
  # bin/ dir. Uses $curated_bin (NOT a bare "/usr/bin:/bin") for the exact
  # same reason as run_daemon_once/run_daemon_once_env: a bare /usr/bin:/bin
  # still resolves the HOST's real systemd-run/systemctl if present, and this
  # test runs FROM INSIDE a real pr-loop-driver-issue* systemd unit (the
  # autonomous loop dogfoods its own test gate), so main()'s startup re-attach
  # (issue #119 pt 3 -- list_active_driver_units + wait_for_driver_unit) would
  # see that genuinely-active host unit and block forever in its reattach poll
  # loop, hanging this whole test suite. $curated_bin already omits
  # node/claude/systemd-run/systemctl (see its build comment above), so it
  # preserves this scenario's PATH-resolution purpose while restoring the
  # systemd isolation every other helper here relies on.
  ( cd "$1" && PATH="$curated_bin" NVM_DIR="$2" LOOP_DAEMON_MAX_ITERATIONS=1 LOOP_DAEMON_SLEEP_FAST=0 LOOP_DAEMON_SLEEP_WATCH=0 LOOP_DAEMON_SLEEP_IDLE=0 LOOP_DAEMON_SLEEP_FALLBACK=0 bash .claude/scripts/loop-daemon.sh )
}

# ---------------------------------------------------------------------------
# 1. action=none: fake loop-event.sh reports nothing actionable. Assert no
#    DRIVER ledger line is written — i.e. ZERO drivers spawned. Note there is
#    deliberately NO 'claude' stub installed for this scenario: if
#    loop-daemon.sh ever tried to spawn one on action=none, the whole run
#    would blow up with "command not found" instead of quietly passing. With
#    claude unresolvable, main()'s startup check (issue #107) writes exactly
#    one 'verdict=startup result=env-error' line — the ONLY line allowed here.
# ---------------------------------------------------------------------------
dir1="$(new_fixture scenario1 '#!/usr/bin/env bash
echo "cadence=IDLE cron=*/15 * * * *"
echo "loop-event: action=none"
exit 0')"
run_daemon_once "$dir1" >/dev/null 2>&1
ledger1="$dir1/.claude/state/loop-runs.log"
check "scenario 1 (action=none): startup env-error is the ONLY ledger line" bash -c '
  [ "$(wc -l < "$1" 2>/dev/null || echo 0)" -eq 1 ] && grep -q "verdict=startup .*result=env-error" "$1"' _ "$ledger1"
check "scenario 1: no driver ledger line was written" bash -c '! grep -q "verdict=advance" "$1"' _ "$ledger1"

# ---------------------------------------------------------------------------
# 2. Broken tick (loop-event.sh exits non-zero): must not spawn a driver
#    either, same as action=none (same startup env-error caveat as scenario 1).
# ---------------------------------------------------------------------------
dir2="$(new_fixture scenario2 '#!/usr/bin/env bash
echo "cadence=WATCH cron=*/5 * * * *"
echo "some diagnostic on a broken tick" >&2
exit 1')"
run_daemon_once "$dir2" >/dev/null 2>&1
ledger2="$dir2/.claude/state/loop-runs.log"
check "scenario 2 (broken tick): startup env-error is the ONLY ledger line" bash -c '
  [ "$(wc -l < "$1" 2>/dev/null || echo 0)" -eq 1 ] && grep -q "verdict=startup .*result=env-error" "$1"' _ "$ledger2"
check "scenario 2: no driver ledger line was written" bash -c '! grep -q "verdict=advance" "$1"' _ "$ledger2"

# ---------------------------------------------------------------------------
# 3. action=advance issue=N: fake claude/setsid/timeout stubs record they ran
#    and emit a fake --output-format json line with a session_id; assert the
#    driver stub actually ran, and the ledger line has the right shape.
# ---------------------------------------------------------------------------
prompt3_dir="$work/scenario3-support"
mkdir -p "$prompt3_dir"
printf 'Run the ADVANCE step of the autonomous PR loop for issue #55.\n' > "$prompt3_dir/prompt.txt"
dir3="$(new_fixture scenario3 "#!/usr/bin/env bash
echo 'cadence=FAST cron=* * * * *'
echo 'loop-event: action=advance issue=55'
echo 'loop-event: model=sonnet'
echo 'loop-event: prompt-file=$prompt3_dir/prompt.txt'
exit 0")"
fake_bin "$dir3" setsid '#!/usr/bin/env bash
# Real setsid re-execs its argv; this stub just execs straight through so the
# fake timeout/claude below still run, but records that it was invoked first.
echo "setsid-ran" >> "'"$dir3"'/setsid.marker"
exec "$@"'
fake_bin "$dir3" timeout '#!/usr/bin/env bash
echo "timeout-ran args=$*" >> "'"$dir3"'/timeout.marker"
# Drop the leading --kill-after=... and the duration positional, exec the rest.
shift # --kill-after=30s
shift # duration (e.g. 90m)
exec "$@"'
fake_bin "$dir3" claude '#!/usr/bin/env bash
echo "claude-ran args=$*" >> "'"$dir3"'/claude.marker"
echo "$CLAUDE_CODE_PRINT_BG_WAIT_CEILING_MS" > "'"$dir3"'/claude.bg-ceiling-env"
echo "{\"session_id\":\"sess-fixture-55\",\"result\":\"ok\"}"
exit 0'
# Post-exit verification (issue #111) now queries bot-gh.sh for an open PR on
# every advance verdict that exits without timing out. Stub it as an already-
# open PR #77, so this scenario's ledger keeps recording a genuine success
# (result=exit, not phantom) — the phantom/offline/classifier paths get their
# own dedicated scenarios below.
fake_bot_gh "$dir3" '#!/usr/bin/env bash
echo "bot-gh-ran args=$*" >> "'"$dir3"'/bot-gh.marker"
echo "77"
exit 0'
run_daemon_once "$dir3" >/dev/null 2>&1
check "scenario 3 (advance): setsid stub was invoked" [ -f "$dir3/setsid.marker" ]
check "scenario 3: timeout stub was invoked" [ -f "$dir3/timeout.marker" ]
check "scenario 3: claude stub was invoked" [ -f "$dir3/claude.marker" ]
check "scenario 3: claude stub received the prompt text" bash -c 'grep -qF "issue #55" "$1"' _ "$dir3/claude.marker"
check "scenario 3: CLAUDE_CODE_PRINT_BG_WAIT_CEILING_MS=0 was exported to the driver (issue #111 pt 4 fail-fast spawn)" bash -c '
  [ "$(cat "$1" 2>/dev/null)" = "0" ]' _ "$dir3/claude.bg-ceiling-env"
ledger3="$dir3/.claude/state/loop-runs.log"
check "scenario 3: exactly one ledger line was appended" [ "$(wc -l < "$ledger3" 2>/dev/null || echo 0)" -eq 1 ]
check "scenario 3: ledger line has pid=/session=/verdict=/ts=/result=/pr= fields (post-exit verify found PR #77)" bash -c '
  grep -Eq "^pid=[0-9]+ session=sess-fixture-55 verdict=advance issue=55 ts=[0-9T:Z-]+ result=exit rc=0 pr=77$" "$1"
' _ "$ledger3"
check "scenario 3: prompt file was cleaned up after the driver ran" [ ! -f "$prompt3_dir/prompt.txt" ]

# ---------------------------------------------------------------------------
# 4. action=feedback pr=N: same driver path, different verdict text, session
#    id missing from the (malformed) driver output -> ledger records 'unknown'.
# ---------------------------------------------------------------------------
prompt4_dir="$work/scenario4-support"
mkdir -p "$prompt4_dir"
printf 'Run the ADDRESS FEEDBACK step for PR #9.\n' > "$prompt4_dir/prompt.txt"
dir4="$(new_fixture scenario4 "#!/usr/bin/env bash
echo 'cadence=FAST cron=* * * * *'
echo 'loop-event: action=feedback pr=9'
echo 'loop-event: model=sonnet'
echo 'loop-event: prompt-file=$prompt4_dir/prompt.txt'
exit 0")"
fake_bin "$dir4" setsid '#!/usr/bin/env bash
exec "$@"'
fake_bin "$dir4" timeout '#!/usr/bin/env bash
shift; shift
exec "$@"'
fake_bin "$dir4" claude '#!/usr/bin/env bash
echo "not valid json output, no session_id here"
exit 0'
run_daemon_once "$dir4" >/dev/null 2>&1
ledger4="$dir4/.claude/state/loop-runs.log"
check "scenario 4 (feedback, no parseable session_id): ledger records session=unknown" bash -c '
  grep -Eq "^pid=[0-9]+ session=unknown verdict=feedback pr=9 ts=[0-9T:Z-]+ result=exit rc=0$" "$1"
' _ "$ledger4"

# ---------------------------------------------------------------------------
# 4b. action=ci-fix pr=N (issue #96): same driver path as feedback, a distinct
#     verdict text, and its own transient unit name
#     (pr-loop-driver-cifix-pr<N>, not pr-loop-driver-pr<N>) so it can never
#     collide with a feedback driver on the same PR number.
# ---------------------------------------------------------------------------
prompt4b_dir="$work/scenario4b-support"
mkdir -p "$prompt4b_dir"
printf 'Run the CI-FIX step for PR #23.
' > "$prompt4b_dir/prompt.txt"
dir4b="$(new_fixture scenario4b "#!/usr/bin/env bash
echo 'cadence=FAST cron=* * * * *'
echo 'loop-event: action=ci-fix pr=23'
echo 'loop-event: model=sonnet'
echo 'loop-event: prompt-file=$prompt4b_dir/prompt.txt'
exit 0")"
fake_bin "$dir4b" setsid '#!/usr/bin/env bash
exec "$@"'
fake_bin "$dir4b" timeout '#!/usr/bin/env bash
shift; shift
exec "$@"'
fake_bin "$dir4b" claude '#!/usr/bin/env bash
echo "{\"session_id\":\"sess-cifix-23\"}"
exit 0'
run_daemon_once "$dir4b" >/dev/null 2>&1
ledger4b="$dir4b/.claude/state/loop-runs.log"
check "scenario 4b (ci-fix): ledger records verdict=ci-fix pr=23" bash -c '
  grep -Eq "^pid=[0-9]+ session=sess-cifix-23 verdict=ci-fix pr=23 ts=[0-9T:Z-]+ result=exit rc=0$" "$1"
' _ "$ledger4b"
check "scenario 4b: prompt file was cleaned up after the driver ran" [ ! -f "$prompt4b_dir/prompt.txt" ]

# ---------------------------------------------------------------------------
# 4c. action=comment-fix pr=N (issue #96 part 2): same driver path as
#     feedback/ci-fix, a distinct verdict text, and its own transient unit
#     name (pr-loop-driver-commentfix-pr<N>, not pr-loop-driver-pr<N> or
#     pr-loop-driver-cifix-pr<N>) so it can never collide with a feedback or
#     ci-fix driver on the same PR number.
# ---------------------------------------------------------------------------
prompt4c_dir="$work/scenario4c-support"
mkdir -p "$prompt4c_dir"
printf 'Run the COMMENT-FIX step for PR #14.
' > "$prompt4c_dir/prompt.txt"
dir4c="$(new_fixture scenario4c "#!/usr/bin/env bash
echo 'cadence=FAST cron=* * * * *'
echo 'loop-event: action=comment-fix pr=14'
echo 'loop-event: model=sonnet'
echo 'loop-event: prompt-file=$prompt4c_dir/prompt.txt'
exit 0")"
fake_bin "$dir4c" setsid '#!/usr/bin/env bash
exec "$@"'
fake_bin "$dir4c" timeout '#!/usr/bin/env bash
shift; shift
exec "$@"'
fake_bin "$dir4c" claude '#!/usr/bin/env bash
echo "{\"session_id\":\"sess-commentfix-14\"}"
exit 0'
run_daemon_once "$dir4c" >/dev/null 2>&1
ledger4c="$dir4c/.claude/state/loop-runs.log"
check "scenario 4c (comment-fix): ledger records verdict=comment-fix pr=14" bash -c '
  grep -Eq "^pid=[0-9]+ session=sess-commentfix-14 verdict=comment-fix pr=14 ts=[0-9T:Z-]+ result=exit rc=0$" "$1"
' _ "$ledger4c"
check "scenario 4c: prompt file was cleaned up after the driver ran" [ ! -f "$prompt4c_dir/prompt.txt" ]

# ---------------------------------------------------------------------------
# 4d. action=rebase pr=N (issue #96 part 3): same driver path as
#     feedback/ci-fix/comment-fix, a distinct verdict text, and its own
#     transient unit name (pr-loop-driver-rebase-pr<N>, not
#     pr-loop-driver-pr<N>/-cifix-pr<N>/-commentfix-pr<N>) so it can never
#     collide with a feedback/ci-fix/comment-fix driver on the same PR number.
# ---------------------------------------------------------------------------
prompt4d_dir="$work/scenario4d-support"
mkdir -p "$prompt4d_dir"
printf 'Run the REBASE step for PR #21.
' > "$prompt4d_dir/prompt.txt"
dir4d="$(new_fixture scenario4d "#!/usr/bin/env bash
echo 'cadence=FAST cron=* * * * *'
echo 'loop-event: action=rebase pr=21'
echo 'loop-event: model=sonnet'
echo 'loop-event: prompt-file=$prompt4d_dir/prompt.txt'
exit 0")"
fake_bin "$dir4d" setsid '#!/usr/bin/env bash
exec "$@"'
fake_bin "$dir4d" timeout '#!/usr/bin/env bash
shift; shift
exec "$@"'
fake_bin "$dir4d" claude '#!/usr/bin/env bash
echo "{\"session_id\":\"sess-rebase-21\"}"
exit 0'
run_daemon_once "$dir4d" >/dev/null 2>&1
ledger4d="$dir4d/.claude/state/loop-runs.log"
check "scenario 4d (rebase): ledger records verdict=rebase pr=21" bash -c '
  grep -Eq "^pid=[0-9]+ session=sess-rebase-21 verdict=rebase pr=21 ts=[0-9T:Z-]+ result=exit rc=0$" "$1"
' _ "$ledger4d"
check "scenario 4d: prompt file was cleaned up after the driver ran" [ ! -f "$prompt4d_dir/prompt.txt" ]

# ---------------------------------------------------------------------------
# 4e. action=resume issue=N (issue #98/#154 -- stall recovery): a resume
#     verdict must actually spawn a driver (NOT fall through to the
#     unrecognized-action branch, which was #154's bug), with its own
#     distinct verdict text (never confused with an advance issue=N verdict
#     for the same issue number).
# ---------------------------------------------------------------------------
prompt4e_dir="$work/scenario4e-support"
mkdir -p "$prompt4e_dir"
printf 'Run the RESUME step for issue #55.
' > "$prompt4e_dir/prompt.txt"
dir4e="$(new_fixture scenario4e "#!/usr/bin/env bash
echo 'cadence=FAST cron=* * * * *'
echo 'loop-event: action=resume issue=55'
echo 'loop-event: model=sonnet'
echo 'loop-event: prompt-file=$prompt4e_dir/prompt.txt'
exit 0")"
fake_bin "$dir4e" setsid '#!/usr/bin/env bash
exec "$@"'
fake_bin "$dir4e" timeout '#!/usr/bin/env bash
shift; shift
exec "$@"'
fake_bin "$dir4e" claude '#!/usr/bin/env bash
echo "claude-ran" >> "'"$dir4e"'/claude.marker"
echo "{\"session_id\":\"sess-resume-55\"}"
exit 0'
run_daemon_once "$dir4e" >/dev/null 2>&1
check "scenario 4e (resume): driver actually spawned (claude ran, NOT the unrecognized-action fallthrough -- issue #154's bug)" [ -f "$dir4e/claude.marker" ]
ledger4e="$dir4e/.claude/state/loop-runs.log"
check "scenario 4e: ledger records verdict=resume issue=55" bash -c '
  grep -Eq "^pid=[0-9]+ session=sess-resume-55 verdict=resume issue=55 ts=[0-9T:Z-]+ result=exit rc=0$" "$1"
' _ "$ledger4e"
check "scenario 4e: prompt file was cleaned up after the driver ran" [ ! -f "$prompt4e_dir/prompt.txt" ]

# ---------------------------------------------------------------------------
# 4f. action=resume issue=N branch=<name> (issue #98/#154): loop-tick.sh's
#     resume verdict may carry an OPTIONAL trailing " branch=<name>" -- even
#     if it reaches this daemon unstripped, driver_unit_name/the ledger must
#     still see the BARE "resume issue=N" shape (the branch is prompt-only
#     context, never part of the verdict/unit-name identity).
# ---------------------------------------------------------------------------
prompt4f_dir="$work/scenario4f-support"
mkdir -p "$prompt4f_dir"
printf 'Run the RESUME step for issue #56.
' > "$prompt4f_dir/prompt.txt"
dir4f="$(new_fixture scenario4f "#!/usr/bin/env bash
echo 'cadence=FAST cron=* * * * *'
echo 'loop-event: action=resume issue=56 branch=feat/issue-56-wip'
echo 'loop-event: model=sonnet'
echo 'loop-event: prompt-file=$prompt4f_dir/prompt.txt'
exit 0")"
fake_bin "$dir4f" setsid '#!/usr/bin/env bash
exec "$@"'
fake_bin "$dir4f" timeout '#!/usr/bin/env bash
shift; shift
exec "$@"'
fake_bin "$dir4f" claude '#!/usr/bin/env bash
echo "{\"session_id\":\"sess-resume-56\"}"
exit 0'
run_daemon_once "$dir4f" >/dev/null 2>&1
ledger4f="$dir4f/.claude/state/loop-runs.log"
check "scenario 4f (resume with branch suffix): ledger records the BARE verdict=resume issue=56 (branch suffix stripped before driver_unit_name/the ledger)" bash -c '
  grep -Eq "^pid=[0-9]+ session=sess-resume-56 verdict=resume issue=56 ts=[0-9T:Z-]+ result=exit rc=0$" "$1"
' _ "$ledger4f"
check "scenario 4f: prompt file was cleaned up after the driver ran" [ ! -f "$prompt4f_dir/prompt.txt" ]

# ---------------------------------------------------------------------------
# 5. Driver timeout: fake timeout stub exits 124 (as GNU timeout does on a
#    real kill) without ever invoking claude; ledger must record
#    result=timeout rc=124.
# ---------------------------------------------------------------------------
prompt5_dir="$work/scenario5-support"
mkdir -p "$prompt5_dir"
printf 'Run the ADVANCE step for issue #3.\n' > "$prompt5_dir/prompt.txt"
dir5="$(new_fixture scenario5 "#!/usr/bin/env bash
echo 'cadence=FAST cron=* * * * *'
echo 'loop-event: action=advance issue=3'
echo 'loop-event: model=sonnet'
echo 'loop-event: prompt-file=$prompt5_dir/prompt.txt'
exit 0")"
fake_bin "$dir5" setsid '#!/usr/bin/env bash
exec "$@"'
fake_bin "$dir5" timeout '#!/usr/bin/env bash
# Simulate a real timeout: the wrapped command never gets to run.
exit 124'
fake_bin "$dir5" claude '#!/usr/bin/env bash
echo "claude-should-not-run" >> "'"$dir5"'/claude.should-not-run"
exit 0'
run_daemon_once "$dir5" >/dev/null 2>&1
ledger5="$dir5/.claude/state/loop-runs.log"
check "scenario 5 (timeout): ledger records result=timeout rc=124" bash -c '
  grep -Eq "^pid=[0-9]+ session=unknown verdict=advance issue=3 ts=[0-9T:Z-]+ result=timeout rc=124$" "$1"
' _ "$ledger5"

# ---------------------------------------------------------------------------
# 6. Startup PATH resolution regression guard (issue #107): the daemon's own
#    PATH lacks BOTH node and claude (mirroring pr-loop.service's minimal
#    systemd PATH before this issue's baked-PATH fix), but a FAKE nvm install
#    is reachable via NVM_DIR. Assert main()'s startup ensure_claude_on_path
#    call (the 4bf7dbb hotfix) resolves node/claude onto PATH BEFORE run_once
#    spawns loop-event.sh, so a node-dependent tick step (stood in here by the
#    fake loop-event.sh itself checking `command -v node`/`command -v claude`)
#    sees them already resolved in the child.
# ---------------------------------------------------------------------------
dir6="$work/scenario6"
fake_nvm_dir="$work/scenario6-nvm"
mkdir -p "$fake_nvm_dir/bin"
cat > "$fake_nvm_dir/nvm.sh" <<EOF
# fake nvm.sh (test fixture only): mimics a real nvm install's auto
# "use default" behavior by prepending a bin dir with fake node/claude onto
# PATH when sourced.
PATH="$fake_nvm_dir/bin:\$PATH"
export PATH
EOF
printf '#!/usr/bin/env bash\nexit 0\n' > "$fake_nvm_dir/bin/node"
chmod +x "$fake_nvm_dir/bin/node"
printf '#!/usr/bin/env bash\nexit 0\n' > "$fake_nvm_dir/bin/claude"
chmod +x "$fake_nvm_dir/bin/claude"

new_fixture scenario6 "#!/usr/bin/env bash
if command -v node >/dev/null 2>&1 && command -v claude >/dev/null 2>&1; then
  : > '$dir6/node-resolved.marker'
else
  : > '$dir6/node-missing.marker'
fi
echo 'cadence=IDLE cron=*/15 * * * *'
echo 'loop-event: action=none'
exit 0" >/dev/null
run_daemon_once_stripped_path "$dir6" "$fake_nvm_dir" >/dev/null 2>&1
check "scenario 6 (startup PATH resolution): node+claude resolved in child before run_once" [ -f "$dir6/node-resolved.marker" ]
check "scenario 6: no node-missing marker was left (node/claude never resolved)" [ ! -f "$dir6/node-missing.marker" ]

# ---------------------------------------------------------------------------
# git_fixture: like new_fixture, but ALSO git-inits the fixture root itself as
# a real repo with an initial commit on `main` — the repo context
# verify_and_classify_post_exit's `git -C "$root" ...` calls operate on for
# scenarios 7-10 below (issue #111 pts 1-2: post-exit verification + the
# debris classifier need a real branch/worktree to classify, not just a
# scripted loop-event.sh).
# ---------------------------------------------------------------------------
git_fixture() {
  local name="$1" body="$2"
  local dir; dir="$(new_fixture "$name" "$body")"
  git -C "$dir" init -q -b main
  git -C "$dir" config user.email test@example.com
  git -C "$dir" config user.name test
  git -C "$dir" commit -q --allow-empty -m init
  printf '%s\n' "$dir"
}

# ---------------------------------------------------------------------------
# 7. Phantom + debris (no deletion): advance issue=77, claude exits 0, fake
#    bot-gh.sh reports NO open PR. issue #77's branch is in the `half-done`
#    state (a commit ahead of main, worktree dirty) — real, unpushed work.
#    Assert the ledger corrects result=exit -> result=phantom (issue #111 pt
#    1's ledger-honesty fix) AND records debris=half-done resumable, and
#    (Case B/C safety) NEITHER the branch NOR its worktree get touched.
# ---------------------------------------------------------------------------
prompt7_dir="$work/scenario7-support"
mkdir -p "$prompt7_dir"
printf 'Run the ADVANCE step for issue #77.\n' > "$prompt7_dir/prompt.txt"
dir7="$(git_fixture scenario7 "#!/usr/bin/env bash
echo 'cadence=FAST cron=* * * * *'
echo 'loop-event: action=advance issue=77'
echo 'loop-event: model=sonnet'
echo 'loop-event: prompt-file=$prompt7_dir/prompt.txt'
exit 0")"
wt7="$work/scenario7-wt"
git -C "$dir7" worktree add -q -b feat/issue-77-broken "$wt7" main
( cd "$wt7" && echo hi > f.txt && git add f.txt && git -c user.email=test@example.com -c user.name=test commit -q -m work && echo dirty >> f.txt )
fake_bin "$dir7" setsid '#!/usr/bin/env bash
exec "$@"'
fake_bin "$dir7" timeout '#!/usr/bin/env bash
shift; shift
exec "$@"'
fake_bin "$dir7" claude '#!/usr/bin/env bash
echo "{\"session_id\":\"sess-77\",\"result\":\"ok\"}"
exit 0'
fake_bot_gh "$dir7" '#!/usr/bin/env bash
# No open PR for this issue — empty stdout, rc=0 (a genuine "queried fine, found nothing").
exit 0'
run_daemon_once "$dir7" >/dev/null 2>&1
ledger7="$dir7/.claude/state/loop-runs.log"
check "scenario 7 (phantom+half-done): ledger corrects result=exit -> result=phantom rc=0" bash -c '
  grep -q "result=phantom rc=0" "$1"' _ "$ledger7"
check "scenario 7: ledger records debris=half-done resumable" bash -c '
  grep -q "debris=half-done resumable" "$1"' _ "$ledger7"
check "scenario 7: ledger never claims action=deleted for half-done debris" bash -c '! grep -q "action=deleted" "$1"' _ "$ledger7"
check "scenario 7 (Case B/C safety): the branch was NOT deleted" bash -c '
  git -C "$1" rev-parse --verify --quiet refs/heads/feat/issue-77-broken >/dev/null 2>&1' _ "$dir7"
check "scenario 7: the worktree was NOT removed" [ -d "$wt7" ]

# ---------------------------------------------------------------------------
# 8. Case A (the ONLY destructive path): advance issue=88, claude exits 0, no
#    open PR, and issue #88's branch is provably `empty` (no commits ahead of
#    main, clean worktree) — the #91/#92 half-born-branch incident this whole
#    feature exists to clean up safely. Assert the branch + worktree ARE
#    deleted and the ledger records result=phantom ... debris=empty action=deleted.
# ---------------------------------------------------------------------------
prompt8_dir="$work/scenario8-support"
mkdir -p "$prompt8_dir"
printf 'Run the ADVANCE step for issue #88.\n' > "$prompt8_dir/prompt.txt"
dir8="$(git_fixture scenario8 "#!/usr/bin/env bash
echo 'cadence=FAST cron=* * * * *'
echo 'loop-event: action=advance issue=88'
echo 'loop-event: model=sonnet'
echo 'loop-event: prompt-file=$prompt8_dir/prompt.txt'
exit 0")"
wt8="$work/scenario8-wt"
git -C "$dir8" branch feat/issue-88-empty main
git -C "$dir8" worktree add -q "$wt8" feat/issue-88-empty
fake_bin "$dir8" setsid '#!/usr/bin/env bash
exec "$@"'
fake_bin "$dir8" timeout '#!/usr/bin/env bash
shift; shift
exec "$@"'
fake_bin "$dir8" claude '#!/usr/bin/env bash
echo "{\"session_id\":\"sess-88\",\"result\":\"ok\"}"
exit 0'
fake_bot_gh "$dir8" '#!/usr/bin/env bash
exit 0'
run_daemon_once "$dir8" >/dev/null 2>&1
ledger8="$dir8/.claude/state/loop-runs.log"
check "scenario 8 (Case A): ledger records result=phantom rc=0 debris=empty action=deleted" bash -c '
  grep -q "result=phantom rc=0.*debris=empty.*action=deleted" "$1"' _ "$ledger8"
check "scenario 8: the empty local branch WAS deleted" bash -c '
  ! git -C "$1" rev-parse --verify --quiet refs/heads/feat/issue-88-empty >/dev/null 2>&1' _ "$dir8"
check "scenario 8: the worktree WAS removed" [ ! -d "$wt8" ]

# ---------------------------------------------------------------------------
# 9. Case C safety, with an open PR (not phantom): advance issue=99, claude
#    exits 0, bot-gh.sh reports an OPEN PR #42, but issue #99's branch is
#    `half-done` (unpushed local changes on top of the pushed commit — e.g. a
#    driver that opened the PR but was killed before pushing a final fixup).
#    Assert NOTHING gets deleted, the PR is still recorded (not phantom), and
#    the ledger records debris=half-done resumable.
# ---------------------------------------------------------------------------
prompt9_dir="$work/scenario9-support"
mkdir -p "$prompt9_dir"
printf 'Run the ADVANCE step for issue #99.\n' > "$prompt9_dir/prompt.txt"
dir9="$(git_fixture scenario9 "#!/usr/bin/env bash
echo 'cadence=FAST cron=* * * * *'
echo 'loop-event: action=advance issue=99'
echo 'loop-event: model=sonnet'
echo 'loop-event: prompt-file=$prompt9_dir/prompt.txt'
exit 0")"
wt9="$work/scenario9-wt"
git -C "$dir9" worktree add -q -b feat/issue-99-mid "$wt9" main
( cd "$wt9" && echo hi > f.txt && git add f.txt && git -c user.email=test@example.com -c user.name=test commit -q -m work && echo dirty >> f.txt )
fake_bin "$dir9" setsid '#!/usr/bin/env bash
exec "$@"'
fake_bin "$dir9" timeout '#!/usr/bin/env bash
shift; shift
exec "$@"'
fake_bin "$dir9" claude '#!/usr/bin/env bash
echo "{\"session_id\":\"sess-99\",\"result\":\"ok\"}"
exit 0'
fake_bot_gh "$dir9" '#!/usr/bin/env bash
echo "42"
exit 0'
run_daemon_once "$dir9" >/dev/null 2>&1
ledger9="$dir9/.claude/state/loop-runs.log"
check "scenario 9 (Case C safety, open PR): ledger records result=exit (NOT phantom), pr=42, debris=half-done resumable" bash -c '
  grep -Eq "result=exit rc=0 pr=42 debris=half-done resumable" "$1"' _ "$ledger9"
check "scenario 9: nothing was deleted — branch still exists" bash -c '
  git -C "$1" rev-parse --verify --quiet refs/heads/feat/issue-99-mid >/dev/null 2>&1' _ "$dir9"
check "scenario 9: nothing was deleted — worktree still exists" [ -d "$wt9" ]

# ---------------------------------------------------------------------------
# 10. Graceful degrade: bot-gh.sh is offline/missing entirely (no stub
#     installed) for an otherwise textbook-empty issue #100 branch. Assert
#     verify_and_classify_post_exit NEVER falsely declares phantom and NEVER
#     deletes anything on a network hiccup — it just records verify=skipped.
# ---------------------------------------------------------------------------
prompt10_dir="$work/scenario10-support"
mkdir -p "$prompt10_dir"
printf 'Run the ADVANCE step for issue #100.\n' > "$prompt10_dir/prompt.txt"
dir10="$(git_fixture scenario10 "#!/usr/bin/env bash
echo 'cadence=FAST cron=* * * * *'
echo 'loop-event: action=advance issue=100'
echo 'loop-event: model=sonnet'
echo 'loop-event: prompt-file=$prompt10_dir/prompt.txt'
exit 0")"
wt10="$work/scenario10-wt"
git -C "$dir10" branch feat/issue-100-empty main
git -C "$dir10" worktree add -q "$wt10" feat/issue-100-empty
fake_bin "$dir10" setsid '#!/usr/bin/env bash
exec "$@"'
fake_bin "$dir10" timeout '#!/usr/bin/env bash
shift; shift
exec "$@"'
fake_bin "$dir10" claude '#!/usr/bin/env bash
echo "{\"session_id\":\"sess-100\",\"result\":\"ok\"}"
exit 0'
# Deliberately NO bot-gh.sh stub installed at all in this fixture.
run_daemon_once "$dir10" >/dev/null 2>&1
ledger10="$dir10/.claude/state/loop-runs.log"
check "scenario 10 (offline bot-gh.sh): ledger records verify=skipped, NOT phantom" bash -c '
  grep -q "verify=skipped" "$1" && ! grep -q "phantom" "$1"' _ "$ledger10"
check "scenario 10: no debris/action fields were recorded (verify never even ran)" bash -c '
  ! grep -Eq "debris=|action=deleted" "$1"' _ "$ledger10"
check "scenario 10: nothing was deleted on the offline path — branch still exists" bash -c '
  git -C "$1" rev-parse --verify --quiet refs/heads/feat/issue-100-empty >/dev/null 2>&1' _ "$dir10"
check "scenario 10: nothing was deleted on the offline path — worktree still exists" [ -d "$wt10" ]

# ---------------------------------------------------------------------------
# 10b. resume verdicts NEVER reach the debris classifier (issue #98/#154):
#      same "empty branch, no open PR" fixture as scenario 8's Case A, but
#      with a resume issue=N verdict instead of advance issue=N, and
#      deliberately NO bot-gh.sh stub installed. Scenario 8 proves an ADVANCE
#      driver's provably-empty branch IS auto-deleted; this proves a RESUME
#      driver's branch is NEVER touched even when it looks identically
#      "empty" by classify_debris's own metric — verify_and_classify_post_exit
#      excludes every non-advance verdict (resume included), so the whole
#      debris path (and the bot-gh.sh PR query it would otherwise make) must
#      never even run. If it did run here, the missing bot-gh.sh stub would
#      make it fail loudly rather than silently.
# ---------------------------------------------------------------------------
prompt10b_dir="$work/scenario10b-support"
mkdir -p "$prompt10b_dir"
printf 'Run the RESUME step for issue #89.\n' > "$prompt10b_dir/prompt.txt"
dir10b="$(git_fixture scenario10b "#!/usr/bin/env bash
echo 'cadence=FAST cron=* * * * *'
echo 'loop-event: action=resume issue=89'
echo 'loop-event: model=sonnet'
echo 'loop-event: prompt-file=$prompt10b_dir/prompt.txt'
exit 0")"
wt10b="$work/scenario10b-wt"
git -C "$dir10b" branch feat/issue-89-empty main
git -C "$dir10b" worktree add -q "$wt10b" feat/issue-89-empty
fake_bin "$dir10b" setsid '#!/usr/bin/env bash
exec "$@"'
fake_bin "$dir10b" timeout '#!/usr/bin/env bash
shift; shift
exec "$@"'
fake_bin "$dir10b" claude '#!/usr/bin/env bash
echo "{\"session_id\":\"sess-89\",\"result\":\"ok\"}"
exit 0'
# Deliberately NO bot-gh.sh stub installed at all in this fixture -- proves
# verify_and_classify_post_exit's GitHub query never even runs for resume.
run_daemon_once "$dir10b" >/dev/null 2>&1
ledger10b="$dir10b/.claude/state/loop-runs.log"
check "scenario 10b (resume debris-exclusion): ledger records the plain verdict, no debris=/pr=/verify= fields (post-exit verify never ran)" bash -c '
  grep -Eq "^pid=[0-9]+ session=sess-89 verdict=resume issue=89 ts=[0-9T:Z-]+ result=exit rc=0$" "$1"' _ "$ledger10b"
check "scenario 10b: ledger never records action=deleted for a resume verdict" bash -c '! grep -q "action=deleted" "$1"' _ "$ledger10b"
check "scenario 10b (debris-exclusion safety): the branch was NOT deleted" bash -c '
  git -C "$1" rev-parse --verify --quiet refs/heads/feat/issue-89-empty >/dev/null 2>&1' _ "$dir10b"
check "scenario 10b: the worktree was NOT removed" [ -d "$wt10b" ]

# ---------------------------------------------------------------------------
# fake_systemd_run: a generic stub that records its full invocation (so a
# scenario can assert on --unit=/RuntimeMaxSec=/--setenv= verbatim) and then
# execs whatever follows the "--" marker, mirroring what real `systemd-run
# --wait` does: block synchronously and relay the wrapped command's own exit
# code as its own (issue #119 pts 1/2: transient-unit spawn + fallback).
# ---------------------------------------------------------------------------
fake_systemd_run() {
  local dir="$1"
  fake_bin "$dir" systemd-run '#!/usr/bin/env bash
echo "systemd-run-args:$*" >> "'"$dir"'/systemd-run.args"
args=("$@")
i=0
for a in "${args[@]}"; do
  [ "$a" = "--" ] && break
  i=$((i + 1))
done
exec "${args[@]:$((i + 1))}"'
}

# ---------------------------------------------------------------------------
# 11. Transient systemd unit path (issue #119 pt 1): advance issue=200, a
#     systemd-run stub IS installed (so `command -v systemd-run` succeeds).
#     Assert: unit naming derived from the verdict + this repo's own slug
#     (pr-loop-driver-scenario11--issue200), RuntimeMaxSec threaded from
#     LOOP_DRIVER_TIMEOUT, the fail-fast bg-wait
#     ceiling passed via --setenv, exit-code propagation into the ledger, and
#     that setsid/timeout (the fallback path) were NEVER invoked.
# ---------------------------------------------------------------------------
prompt11_dir="$work/scenario11-support"
mkdir -p "$prompt11_dir"
printf 'Run the ADVANCE step for issue #200.\n' > "$prompt11_dir/prompt.txt"
dir11="$(new_fixture scenario11 "#!/usr/bin/env bash
echo 'cadence=FAST cron=* * * * *'
echo 'loop-event: action=advance issue=200'
echo 'loop-event: model=sonnet'
echo 'loop-event: prompt-file=$prompt11_dir/prompt.txt'
exit 0")"
fake_systemd_run "$dir11"
fake_bin "$dir11" claude '#!/usr/bin/env bash
echo "claude-ran args=$*" >> "'"$dir11"'/claude.marker"
echo "{\"session_id\":\"sess-200\",\"result\":\"ok\"}"
exit 0'
fake_bot_gh "$dir11" '#!/usr/bin/env bash
echo "205"
exit 0'
run_daemon_once_env "$dir11" LOOP_DRIVER_TIMEOUT=45m >/dev/null 2>&1
check "scenario 11 (systemd-run path): stub was invoked" [ -f "$dir11/systemd-run.args" ]
check "scenario 11: unit name derived from the verdict + repo slug (pr-loop-driver-scenario11--issue200)" bash -c '
  grep -qF -- "--unit=pr-loop-driver-scenario11--issue200" "$1"' _ "$dir11/systemd-run.args"
check "scenario 11: RuntimeMaxSec threaded from LOOP_DRIVER_TIMEOUT=45m" bash -c '
  grep -qF -- "RuntimeMaxSec=45m" "$1"' _ "$dir11/systemd-run.args"
check "scenario 11: CLAUDE_CODE_PRINT_BG_WAIT_CEILING_MS passed via --setenv (issue #111 pt 4 preserved)" bash -c '
  grep -qF -- "--setenv=CLAUDE_CODE_PRINT_BG_WAIT_CEILING_MS=0" "$1"' _ "$dir11/systemd-run.args"
check "scenario 11: --working-directory pins the transient unit to the repo root (not \$HOME)" bash -c '
  grep -qF -- "--working-directory=$2" "$1"' _ "$dir11/systemd-run.args" "$dir11"
check "scenario 11: claude stub was invoked (under the transient unit)" [ -f "$dir11/claude.marker" ]
check "scenario 11: claude stub received the prompt text" bash -c 'grep -qF "issue #200" "$1"' _ "$dir11/claude.marker"
check "scenario 11: setsid (fallback path) was NOT invoked" [ ! -f "$dir11/setsid.marker" ]
check "scenario 11: timeout (fallback path) was NOT invoked" [ ! -f "$dir11/timeout.marker" ]
ledger11="$dir11/.claude/state/loop-runs.log"
check "scenario 11: ledger records rc=0 propagated + pr=205 (post-exit verify)" bash -c '
  grep -Eq "verdict=advance issue=200 ts=[0-9T:Z-]+ result=exit rc=0 pr=205" "$1"' _ "$ledger11"

# ---------------------------------------------------------------------------
# 12. Transient systemd unit path, feedback verdict: unit naming derived as
#     pr-loop-driver-pr<N> (not pr-loop-driver-issue<N>), and exit-code
#     propagation still lands in the ledger for a non-advance verdict too.
# ---------------------------------------------------------------------------
prompt12_dir="$work/scenario12-support"
mkdir -p "$prompt12_dir"
printf 'Run the ADDRESS FEEDBACK step for PR #201.\n' > "$prompt12_dir/prompt.txt"
dir12="$(new_fixture scenario12 "#!/usr/bin/env bash
echo 'cadence=FAST cron=* * * * *'
echo 'loop-event: action=feedback pr=201'
echo 'loop-event: model=sonnet'
echo 'loop-event: prompt-file=$prompt12_dir/prompt.txt'
exit 0")"
fake_systemd_run "$dir12"
fake_bin "$dir12" claude '#!/usr/bin/env bash
echo "{\"session_id\":\"sess-201\",\"result\":\"ok\"}"
exit 0'
run_daemon_once "$dir12" >/dev/null 2>&1
check "scenario 12: unit name derived from a feedback verdict + repo slug (pr-loop-driver-scenario12--pr201)" bash -c '
  grep -qF -- "--unit=pr-loop-driver-scenario12--pr201" "$1"' _ "$dir12/systemd-run.args"
ledger12="$dir12/.claude/state/loop-runs.log"
check "scenario 12: ledger records the feedback verdict with rc=0 propagated" bash -c '
  grep -Eq "verdict=feedback pr=201 ts=[0-9T:Z-]+ result=exit rc=0" "$1"' _ "$ledger12"

# ---------------------------------------------------------------------------
# 12b. Transient systemd unit path, resume verdict (issue #98/#154): unit
#      naming derived as pr-loop-driver-resume-issue<N> (NOT
#      pr-loop-driver-issue<N> -- that shape is reserved for a fresh advance
#      driver on the SAME issue number), and exit-code propagation still
#      lands in the ledger.
# ---------------------------------------------------------------------------
prompt12b_dir="$work/scenario12b-support"
mkdir -p "$prompt12b_dir"
printf 'Run the RESUME step for issue #202.\n' > "$prompt12b_dir/prompt.txt"
dir12b="$(new_fixture scenario12b "#!/usr/bin/env bash
echo 'cadence=FAST cron=* * * * *'
echo 'loop-event: action=resume issue=202'
echo 'loop-event: model=sonnet'
echo 'loop-event: prompt-file=$prompt12b_dir/prompt.txt'
exit 0")"
fake_systemd_run "$dir12b"
fake_bin "$dir12b" claude '#!/usr/bin/env bash
echo "{\"session_id\":\"sess-202\",\"result\":\"ok\"}"
exit 0'
run_daemon_once "$dir12b" >/dev/null 2>&1
check "scenario 12b: unit name derived from a resume verdict + repo slug (pr-loop-driver-scenario12b--resume-issue202, distinct from advance's pr-loop-driver-scenario12b--issue202)" bash -c '
  grep -qF -- "--unit=pr-loop-driver-scenario12b--resume-issue202" "$1"' _ "$dir12b/systemd-run.args"
ledger12b="$dir12b/.claude/state/loop-runs.log"
check "scenario 12b: ledger records the resume verdict with rc=0 propagated" bash -c '
  grep -Eq "verdict=resume issue=202 ts=[0-9T:Z-]+ result=exit rc=0" "$1"' _ "$ledger12b"

# ---------------------------------------------------------------------------
# 13. Startup re-attach (issue #119 pt 3): a driver unit for issue #300 is
#     ALREADY active (left running by a previous, now-dead daemon) when this
#     daemon process starts, carrying THIS fixture's own slug
#     (pr-loop-driver-scenario13--issue300, issue #227). A fake `systemctl`
#     stub answers list-units with that one active unit, then is-active as
#     already finished, then show with ExecMainCode=exited/ExecMainStatus=0.
#     Assert: NO new driver is spawned (no systemd-run/setsid/timeout/claude
#     invocation at all), the re-attach waits and runs the SAME post-exit
#     verify + ledger path a fresh spawn would have (pr=301 found via the
#     fake bot-gh.sh), and the ledger is tagged reattached=true.
# ---------------------------------------------------------------------------
dir13="$(new_fixture scenario13 "#!/usr/bin/env bash
echo 'cadence=IDLE cron=*/15 * * * *'
echo 'loop-event: action=none'
exit 0")"
fake_bin "$dir13" systemctl '#!/usr/bin/env bash
echo "systemctl-args:$*" >> "'"$dir13"'/systemctl.calls"
case "$*" in
  *list-units*)
    echo "pr-loop-driver-scenario13--issue300.service loaded active running Driver for issue 300"
    exit 0
    ;;
  *is-active*)
    echo "failed"
    exit 1
    ;;
  *"-p ExecMainCode"*)
    echo "exited"
    exit 0
    ;;
  *"-p ExecMainStatus"*)
    echo "0"
    exit 0
    ;;
esac
exit 0'
# Present but never expected to run — its mere presence lets main()'s startup
# ensure_claude_on_path succeed so the ONLY ledger line is the re-attach one.
fake_bin "$dir13" claude '#!/usr/bin/env bash
echo "claude-should-not-run" >> "'"$dir13"'/claude.should-not-run"
exit 0'
fake_bot_gh "$dir13" '#!/usr/bin/env bash
echo "301"
exit 0'
run_daemon_once "$dir13" >/dev/null 2>&1
ledger13="$dir13/.claude/state/loop-runs.log"
check "scenario 13 (startup re-attach): claude was NEVER invoked (no duplicate spawn)" [ ! -f "$dir13/claude.should-not-run" ]
check "scenario 13: no systemd-run/setsid/timeout marker (no fresh spawn attempted)" bash -c '
  [ ! -f "$1/systemd-run.args" ] && [ ! -f "$1/setsid.marker" ] && [ ! -f "$1/timeout.marker" ]' _ "$dir13"
check "scenario 13: systemctl was polled (list-units + is-active + show)" bash -c '
  grep -q "list-units" "$1" && grep -q "is-active" "$1" && grep -q "show" "$1"' _ "$dir13/systemctl.calls"
check "scenario 13: exactly one ledger line (the re-attach line only)" [ "$(wc -l < "$ledger13" 2>/dev/null || echo 0)" -eq 1 ]
check "scenario 13: ledger records the reattached verdict, rc=0, pr=301, reattached=true" bash -c '
  grep -Eq "^pid=unknown session=unknown verdict=advance issue=300 ts=[0-9T:Z-]+ result=exit rc=0 pr=301 reattached=true$" "$1"' _ "$ledger13"

# ---------------------------------------------------------------------------
# 14. rc normalization (issue #119 post-review finding #1): a systemd-enforced
#     RuntimeMaxSec timeout relays rc=143 (128+SIGTERM) from `systemd-run
#     --wait`, NOT GNU timeout's 124/137. A fake systemd-run stub simulates
#     this (it genuinely runs the wrapped command — the start-marker gets
#     touched, claude actually runs — but always reports rc=143 regardless of
#     the wrapped command's real exit code), and a fake systemctl stub answers
#     the unit's own `Result` property as "timeout". Assert: the ledger
#     records the NORMALIZED result=timeout rc=124 (not rc=143), and
#     verify_and_classify_post_exit was SKIPPED (no pr=/debris= fields) —
#     exactly like the fallback path's genuine 124/137 case, converging both
#     spawn paths on the identical downstream classification.
# ---------------------------------------------------------------------------
prompt14_dir="$work/scenario14-support"
mkdir -p "$prompt14_dir"
printf 'Run the ADVANCE step for issue #400.\n' > "$prompt14_dir/prompt.txt"
dir14="$(new_fixture scenario14 "#!/usr/bin/env bash
echo 'cadence=FAST cron=* * * * *'
echo 'loop-event: action=advance issue=400'
echo 'loop-event: model=sonnet'
echo 'loop-event: prompt-file=$prompt14_dir/prompt.txt'
exit 0")"
fake_bin "$dir14" systemd-run '#!/usr/bin/env bash
echo "systemd-run-args:$*" >> "'"$dir14"'/systemd-run.args"
args=("$@")
i=0
for a in "${args[@]}"; do
  [ "$a" = "--" ] && break
  i=$((i + 1))
done
"${args[@]:$((i + 1))}" >/dev/null 2>&1
exit 143'
fake_bin "$dir14" systemctl '#!/usr/bin/env bash
echo "systemctl-args:$*" >> "'"$dir14"'/systemctl.calls"
case "$*" in
  *"reset-failed"*) exit 0 ;;
  *"-p Result"*) echo "timeout"; exit 0 ;;
  *) exit 0 ;;
esac'
fake_bin "$dir14" claude '#!/usr/bin/env bash
echo "claude-ran args=$*" >> "'"$dir14"'/claude.marker"
echo "{\"session_id\":\"sess-400\",\"result\":\"ok\"}"
exit 0'
# bot-gh.sh deliberately NOT stubbed — verify_and_classify_post_exit must
# never even reach it for a (normalized) timeout rc.
run_daemon_once "$dir14" >/dev/null 2>&1
ledger14="$dir14/.claude/state/loop-runs.log"
check "scenario 14 (rc normalization): claude stub still ran (real work happened before the kill)" [ -f "$dir14/claude.marker" ]
check "scenario 14: systemctl Result property was queried" bash -c 'grep -qF -- "-p Result" "$1"' _ "$dir14/systemctl.calls"
check "scenario 14: ledger normalizes rc=143 -> result=timeout rc=124" bash -c '
  grep -Eq "verdict=advance issue=400 ts=[0-9T:Z-]+ result=timeout rc=124$" "$1"' _ "$ledger14"
check "scenario 14: verify_and_classify_post_exit was skipped (no pr=/debris= fields)" bash -c '
  ! grep -Eq "pr=|debris=" "$1"' _ "$ledger14"

# ---------------------------------------------------------------------------
# 15. Spawn/connect failure fallback (issue #119 post-review finding #2): a
#     fake systemd-run stub simulates a --user bus connect failure — it
#     records its invocation but NEVER execs the wrapped command at all (no
#     start-marker ever appears), exiting 1 exactly like a real connect
#     failure would (e.g. classic cron with no XDG_RUNTIME_DIR/session, or the
#     user manager not running/lingering). Assert: run_driver detects the
#     missing start-marker and falls through to the setsid+timeout fallback,
#     so the driver still actually runs exactly once (setsid/timeout/claude
#     stubs all invoked), and the ledger records a genuine result — NOT a
#     spawn-error or a phantom.
# ---------------------------------------------------------------------------
prompt15_dir="$work/scenario15-support"
mkdir -p "$prompt15_dir"
printf 'Run the ADVANCE step for issue #500.\n' > "$prompt15_dir/prompt.txt"
dir15="$(new_fixture scenario15 "#!/usr/bin/env bash
echo 'cadence=FAST cron=* * * * *'
echo 'loop-event: action=advance issue=500'
echo 'loop-event: model=sonnet'
echo 'loop-event: prompt-file=$prompt15_dir/prompt.txt'
exit 0")"
fake_bin "$dir15" systemd-run '#!/usr/bin/env bash
echo "systemd-run-args:$*" >> "'"$dir15"'/systemd-run.args"
echo "Failed to connect to bus: no such file or directory" >&2
exit 1'
fake_bin "$dir15" setsid '#!/usr/bin/env bash
echo "setsid-ran" >> "'"$dir15"'/setsid.marker"
exec "$@"'
fake_bin "$dir15" timeout '#!/usr/bin/env bash
echo "timeout-ran args=$*" >> "'"$dir15"'/timeout.marker"
shift; shift
exec "$@"'
fake_bin "$dir15" claude '#!/usr/bin/env bash
echo "claude-ran args=$*" >> "'"$dir15"'/claude.marker"
echo "{\"session_id\":\"sess-500\",\"result\":\"ok\"}"
exit 0'
fake_bot_gh "$dir15" '#!/usr/bin/env bash
echo "501"
exit 0'
run_daemon_once "$dir15" >/dev/null 2>&1
check "scenario 15 (spawn-failure fallback): systemd-run stub was invoked (attempted first)" [ -f "$dir15/systemd-run.args" ]
check "scenario 15: fallback setsid stub ran after the connect failure" [ -f "$dir15/setsid.marker" ]
check "scenario 15: fallback timeout stub ran after the connect failure" [ -f "$dir15/timeout.marker" ]
check "scenario 15: fallback claude stub actually ran the driver" [ -f "$dir15/claude.marker" ]
check "scenario 15: claude ran exactly once (no double-spawn)" bash -c '[ "$(wc -l < "$1")" -eq 1 ]' _ "$dir15/claude.marker"
ledger15="$dir15/.claude/state/loop-runs.log"
check "scenario 15: ledger records a genuine result via the fallback (NOT spawn-error/phantom)" bash -c '
  grep -Eq "verdict=advance issue=500 ts=[0-9T:Z-]+ result=exit rc=0 pr=501" "$1"' _ "$ledger15"
check "scenario 15: ledger never records result=spawn-error" bash -c '! grep -q "spawn-error" "$1"' _ "$ledger15"

# ---------------------------------------------------------------------------
# 16. Foreign-slug unit ignored by startup re-attach (issue #227): an active
#     pr-loop-driver-* unit belongs to a DIFFERENT repo's slug
#     ("otherrepo"), not this fixture's own ("scenario16"). Assert: it is
#     NEVER waited on (no is-active/show query for it at all), never
#     ledgered, and a clear log line explains why it was left alone.
# ---------------------------------------------------------------------------
dir16="$(new_fixture scenario16 "#!/usr/bin/env bash
echo 'cadence=IDLE cron=*/15 * * * *'
echo 'loop-event: action=none'
exit 0")"
fake_bin "$dir16" systemctl '#!/usr/bin/env bash
echo "systemctl-args:$*" >> "'"$dir16"'/systemctl.calls"
case "$*" in
  *list-units*)
    echo "pr-loop-driver-otherrepo-issue999.service loaded active running Driver for a different repo"
    exit 0
    ;;
  *) exit 0 ;;
esac'
out16="$(run_daemon_once "$dir16" 2>&1)"
check "scenario 16 (foreign slug): systemctl list-units was queried" bash -c 'grep -q "list-units" "$1"' _ "$dir16/systemctl.calls"
check "scenario 16: the foreign unit was NEVER polled via is-active (never waited on)" bash -c '! grep -q "is-active" "$1"' _ "$dir16/systemctl.calls"
check "scenario 16: log explains the foreign unit was left to its own daemon" bash -c '
  printf "%s" "$1" | grep -qi "presumably a different repo"' _ "$out16"
ledger16="$dir16/.claude/state/loop-runs.log"
check "scenario 16: no ledger line for the foreign driver (no verdict=advance issue=999)" bash -c '! grep -q "issue=999" "$1"' _ "$ledger16"
check "scenario 16: startup env-error is the ONLY ledger line (no reattach happened)" bash -c '
  [ "$(wc -l < "$1" 2>/dev/null || echo 0)" -eq 1 ] && grep -q "verdict=startup .*result=env-error" "$1"' _ "$ledger16"

# ---------------------------------------------------------------------------
# 17. Legacy unslugged unit ADOPTED on re-attach (issue #227 migration): the
#     active unit "pr-loop-driver-issue350" carries NO repo slug at all (the
#     pre-#227 shape). Exactly ONE repo is registered on this user (a single
#     pr-loop-<slug>.service unit FILE, this fixture's own "scenario17"), so
#     the migration rule says it's safe to assume the legacy unit is ours.
#     Assert: it IS waited on and ledgered (reattached=true), exactly like a
#     slugged unit would be.
# ---------------------------------------------------------------------------
dir17="$(new_fixture scenario17 "#!/usr/bin/env bash
echo 'cadence=IDLE cron=*/15 * * * *'
echo 'loop-event: action=none'
exit 0")"
fake_bin "$dir17" systemctl '#!/usr/bin/env bash
echo "systemctl-args:$*" >> "'"$dir17"'/systemctl.calls"
case "$*" in
  *list-units*)
    echo "pr-loop-driver-issue350.service loaded active running legacy unslugged driver"
    exit 0
    ;;
  *list-unit-files*)
    echo "pr-loop-scenario17.service enabled"
    exit 0
    ;;
  *is-active*)
    echo "failed"
    exit 1
    ;;
  *"-p ExecMainCode"*)
    echo "exited"
    exit 0
    ;;
  *"-p ExecMainStatus"*)
    echo "0"
    exit 0
    ;;
esac
exit 0'
fake_bin "$dir17" claude '#!/usr/bin/env bash
echo "claude-should-not-run" >> "'"$dir17"'/claude.should-not-run"
exit 0'
fake_bot_gh "$dir17" '#!/usr/bin/env bash
echo "351"
exit 0'
out17="$(run_daemon_once "$dir17" 2>&1)"
check "scenario 17 (legacy, one repo registered): claude was NEVER invoked (re-attached, not re-spawned)" [ ! -f "$dir17/claude.should-not-run" ]
check "scenario 17: log says the legacy unit was adopted" bash -c 'printf "%s" "$1" | grep -qi "adopted"' _ "$out17"
ledger17="$dir17/.claude/state/loop-runs.log"
check "scenario 17: ledger records the adopted legacy verdict, rc=0, pr=351, reattached=true" bash -c '
  grep -Eq "^pid=unknown session=unknown verdict=advance issue=350 ts=[0-9T:Z-]+ result=exit rc=0 pr=351 reattached=true$" "$1"' _ "$ledger17"

# ---------------------------------------------------------------------------
# 18. Legacy unslugged unit LEFT ALONE on re-attach (issue #227 migration):
#     same shape as scenario 17's active unit, but list-unit-files now
#     reports TWO registered repos ("scenario18" and "otherrepo") -- the
#     migration rule refuses to guess which one the unslugged unit belongs
#     to. Assert: it is NEVER waited on or ledgered, and a clear log line
#     explains why.
# ---------------------------------------------------------------------------
dir18="$(new_fixture scenario18 "#!/usr/bin/env bash
echo 'cadence=IDLE cron=*/15 * * * *'
echo 'loop-event: action=none'
exit 0")"
fake_bin "$dir18" systemctl '#!/usr/bin/env bash
echo "systemctl-args:$*" >> "'"$dir18"'/systemctl.calls"
case "$*" in
  *list-units*)
    echo "pr-loop-driver-issue400.service loaded active running legacy unslugged driver"
    exit 0
    ;;
  *list-unit-files*)
    printf "pr-loop-scenario18.service enabled\npr-loop-otherrepo.service enabled\n"
    exit 0
    ;;
  *) exit 0 ;;
esac'
out18="$(run_daemon_once "$dir18" 2>&1)"
check "scenario 18 (legacy, two repos registered): the legacy unit was NEVER polled via is-active" bash -c '! grep -q "is-active" "$1"' _ "$dir18/systemctl.calls"
check "scenario 18: log says the legacy unit was left alone, citing 2 registered repos" bash -c '
  printf "%s" "$1" | grep -qi "left alone" && printf "%s" "$1" | grep -q "2 repos"' _ "$out18"
ledger18="$dir18/.claude/state/loop-runs.log"
check "scenario 18: no ledger line for the legacy driver (no verdict=advance issue=400)" bash -c '! grep -q "issue=400" "$1"' _ "$ledger18"
check "scenario 18: startup env-error is the ONLY ledger line (no reattach happened)" bash -c '
  [ "$(wc -l < "$1" 2>/dev/null || echo 0)" -eq 1 ] && grep -q "verdict=startup .*result=env-error" "$1"' _ "$ledger18"

# ---------------------------------------------------------------------------
# 19. Prefix-overlap foreign slug ignored by startup re-attach (issue #232
#     review finding): this fixture's own basename is "my" (slug "my"), so
#     its own prefix is "pr-loop-driver-my-". An active unit
#     "pr-loop-driver-my-proj-issue5.service" belongs to an UNRELATED repo
#     slugged "my-proj" -- its name happens to start with this fixture's own
#     prefix, and its remainder ("proj-issue5") even satisfies the bare shell
#     glob `pr*` (it only checks the leading two characters). Before this
#     fix, verdict_from_unit_name would have misparsed this as
#     "feedback pr=oj-issue5" and reattach_orphaned_drivers would have waited
#     on / ledgered someone else's driver. Assert: it is NEVER waited on (no
#     is-active/show query), never ledgered, and the ledger stays unpolluted
#     (only the startup env-error line).
# ---------------------------------------------------------------------------
dir19="$(new_fixture my "#!/usr/bin/env bash
echo 'cadence=IDLE cron=*/15 * * * *'
echo 'loop-event: action=none'
exit 0")"
fake_bin "$dir19" systemctl '#!/usr/bin/env bash
echo "systemctl-args:$*" >> "'"$dir19"'/systemctl.calls"
case "$*" in
  *list-units*)
    echo "pr-loop-driver-my-proj-issue5.service loaded active running overlapping foreign repo my-proj"
    exit 0
    ;;
  *) exit 0 ;;
esac'
run_daemon_once "$dir19" >/dev/null 2>&1
check "scenario 19 (prefix-overlap foreign slug): the overlapping unit was NEVER polled via is-active (never waited on)" bash -c '! grep -q "is-active" "$1"' _ "$dir19/systemctl.calls"
ledger19="$dir19/.claude/state/loop-runs.log"
check "scenario 19: no ledger line for the foreign driver (no verdict=feedback pr=oj-issue5 or similar misparse)" bash -c '! grep -q "oj-issue5" "$1"' _ "$ledger19"
check "scenario 19: startup env-error is the ONLY ledger line (no reattach happened, ledger unpolluted)" bash -c '
  [ "$(wc -l < "$1" 2>/dev/null || echo 0)" -eq 1 ] && grep -q "verdict=startup .*result=env-error" "$1"' _ "$ledger19"

# ---------------------------------------------------------------------------
# 20. count_registered_repos counts a TRANSIENT pr-loop-driver-* unit listed
#     in list-unit-files (issue #232 review finding: real systemd 259 DOES
#     list a transient unit there while active/pending GC, e.g.
#     "pr-loop-driver-issue227.service transient -") -- the
#     grep -v '^pr-loop-driver-' filter must still exclude it from the
#     registered-repo count. Exercised indirectly via a legacy-adoption
#     re-attach scenario: list-unit-files reports ONE real persistent daemon
#     unit PLUS one transient driver unit; the legacy unit must still be
#     adopted (count must read as 1, not 2).
# ---------------------------------------------------------------------------
dir20="$(new_fixture scenario20 "#!/usr/bin/env bash
echo 'cadence=IDLE cron=*/15 * * * *'
echo 'loop-event: action=none'
exit 0")"
fake_bin "$dir20" systemctl '#!/usr/bin/env bash
echo "systemctl-args:$*" >> "'"$dir20"'/systemctl.calls"
case "$*" in
  *list-units*)
    echo "pr-loop-driver-issue450.service loaded active running legacy unslugged driver"
    exit 0
    ;;
  *list-unit-files*)
    printf "pr-loop-scenario20.service enabled\npr-loop-driver-issue450.service transient -\n"
    exit 0
    ;;
  *is-active*)
    echo "failed"
    exit 1
    ;;
  *"-p ExecMainCode"*)
    echo "exited"
    exit 0
    ;;
  *"-p ExecMainStatus"*)
    echo "0"
    exit 0
    ;;
esac
exit 0'
fake_bin "$dir20" claude '#!/usr/bin/env bash
echo "claude-should-not-run" >> "'"$dir20"'/claude.should-not-run"
exit 0'
fake_bot_gh "$dir20" '#!/usr/bin/env bash
echo "451"
exit 0'
out20="$(run_daemon_once "$dir20" 2>&1)"
check "scenario 20 (transient unit in list-unit-files): the legacy unit was still adopted (count_registered_repos correctly reads 1, not 2)" bash -c 'printf "%s" "$1" | grep -qi "adopted"' _ "$out20"
check "scenario 20: claude was NEVER invoked (re-attached, not re-spawned)" [ ! -f "$dir20/claude.should-not-run" ]
ledger20="$dir20/.claude/state/loop-runs.log"
check "scenario 20: ledger records the adopted legacy verdict, reattached=true" bash -c '
  grep -Eq "^pid=unknown session=unknown verdict=advance issue=450 ts=[0-9T:Z-]+ result=exit rc=0 pr=451 reattached=true$" "$1"' _ "$ledger20"

# ---------------------------------------------------------------------------
# 21. Startup re-attach double-hyphen collision guard (issue #227 review,
#     second pass): this fixture's own basename is "a" (slug "a"), so its own
#     prefix is "pr-loop-driver-a--". Three ACTIVE units belong to UNRELATED
#     repos whose slugs EXTEND ours with exactly the literal text a shape
#     keyword would start with -- "a-rebase" (feedback pr=5),
#     "a-resume" (advance issue=5), and "a-cifix" (feedback pr=7). Under the
#     OLD single-hyphen scheme these were byte-identical to OUR OWN
#     "rebase pr=5"/"resume issue=5"/"ci-fix pr=7" unit names; under the
#     double-hyphen fix none of them even carries our own "pr-loop-driver-a--"
#     prefix. A FOURTH active unit, "pr-loop-driver-a--issue9.service", IS
#     genuinely ours (slug "a", advance issue=9) -- included to prove the fix
#     doesn't just reject everything, it still correctly re-attaches to our
#     own driver alongside ignoring the three foreign ones. Assert: none of
#     the three foreign units are ever waited on/ledgered, our own unit IS,
#     and the ledger ends up with exactly that one reattach line.
# ---------------------------------------------------------------------------
dir21="$(new_fixture a "#!/usr/bin/env bash
echo 'cadence=IDLE cron=*/15 * * * *'
echo 'loop-event: action=none'
exit 0")"
fake_bin "$dir21" systemctl '#!/usr/bin/env bash
echo "systemctl-args:$*" >> "'"$dir21"'/systemctl.calls"
case "$*" in
  *list-units*)
    echo "pr-loop-driver-a-rebase--pr5.service loaded active running foreign repo a-rebase feedback pr5"
    echo "pr-loop-driver-a-resume--issue5.service loaded active running foreign repo a-resume advance issue5"
    echo "pr-loop-driver-a-cifix--pr7.service loaded active running foreign repo a-cifix feedback pr7"
    echo "pr-loop-driver-a--issue9.service loaded active running our own advance issue9"
    exit 0
    ;;
  *is-active*)
    echo "failed"
    exit 1
    ;;
  *"-p ExecMainCode"*)
    echo "exited"
    exit 0
    ;;
  *"-p ExecMainStatus"*)
    echo "0"
    exit 0
    ;;
  *) exit 0 ;;
esac'
fake_bin "$dir21" claude '#!/usr/bin/env bash
echo "claude-should-not-run" >> "'"$dir21"'/claude.should-not-run"
exit 0'
fake_bot_gh "$dir21" '#!/usr/bin/env bash
echo "10"
exit 0'
out21="$(run_daemon_once "$dir21" 2>&1)"
check "scenario 21 (double-hyphen collision guard): claude was NEVER invoked (no fresh spawn, only possible reattach)" [ ! -f "$dir21/claude.should-not-run" ]
check "scenario 21: log explains each foreign unit (a-rebase/a-resume/a-cifix) was left to its own daemon" bash -c '
  n="$(printf "%s" "$1" | grep -ci "presumably a different repo")"; [ "$n" -ge 3 ]' _ "$out21"
check "scenario 21: log says our own unit (issue9) was found and waited on" bash -c '
  printf "%s" "$1" | grep -q "found active driver unit .pr-loop-driver-a--issue9. from a previous daemon (advance issue=9)"' _ "$out21"
ledger21="$dir21/.claude/state/loop-runs.log"
check "scenario 21: no ledger line for any foreign driver (no verdict=feedback pr=5, verdict=advance issue=5, or verdict=feedback pr=7 from a foreign repo)" bash -c '
  ! grep -Eq "verdict=(feedback pr=5|advance issue=5|feedback pr=7) " "$1"' _ "$ledger21"
check "scenario 21: exactly one ledger line (our own reattach only)" [ "$(wc -l < "$ledger21" 2>/dev/null || echo 0)" -eq 1 ]
check "scenario 21: ledger records our own reattached verdict, rc=0, pr=10, reattached=true" bash -c '
  grep -Eq "^pid=unknown session=unknown verdict=advance issue=9 ts=[0-9T:Z-]+ result=exit rc=0 pr=10 reattached=true$" "$1"' _ "$ledger21"

echo ""
if [ "$fail" -eq 0 ]; then
  echo "loop-daemon.test.sh: PASS ($ok checks)"
  exit 0
else
  echo "loop-daemon.test.sh: FAIL (see FAIL lines above)"
  exit 1
fi
