#!/usr/bin/env bash
# loop-daemon.sh — the forever loop for the cron-less autonomous PR loop
# (issue #102). Replaces the session-scoped CronCreate loop: systemd (user)
# supervises THIS process (pr-loop.service, Restart=always) instead of a
# Claude Code session that dies with the session that armed it.
#
# Each iteration: run loop-event.sh (which runs the deterministic tick via
# loop-tick.sh); on `loop-event: action=none` sleep and repeat WITHOUT
# spawning anything; on an actionable verdict, spawn exactly ONE contained
# driver session, ledger it, then sleep for however long the tick's census
# cadence line says. Never runs two driver sessions concurrently — this loop
# is itself single-threaded/sequential, and loop-tick.sh's own spawn lock
# additionally guards against a second overlapping tick anywhere else
# (e.g. the legacy /pr-loop cron still armed at the same time) double-firing
# the same ADVANCE.
#
# DRIVER CONTAINMENT (claude-code#29096): a driver is spawned via `setsid`
# (its own session/process group, independent of this daemon's) wrapped in
# `timeout <LOOP_DRIVER_TIMEOUT, default 90m>` with `--kill-after=30s`; on
# timeout the whole process GROUP is targeted (not just the immediate child)
# so a driver's own bash children can never be orphaned by a bare SIGTERM.
#
# RUN LEDGER: one line per driver appended to .claude/state/loop-runs.log:
#   pid=<pgid> session=<session_id> verdict=<advance issue=N|feedback pr=N|ci-fix pr=N|comment-fix pr=N|rebase pr=N|resume issue=N> ts=<ISO8601> [result=exit|timeout|phantom rc=N] [pr=N] [debris=empty|publishable|half-done [action=deleted|resumable]] [verify=skipped]
# session_id is parsed out of the driver's own --output-format json stdout,
# so a hung/dead driver can be inspected later with
# `claude --resume <session_id> --fork-session` (safe while it's still
# running; transcripts are append-only JSONL). .claude/state/ is gitignored —
# this ledger is never committed.
#
# POST-EXIT VERIFICATION + DEBRIS CLASSIFIER (issue #111): two incident
# classes wedged the loop before this fix — (1) a driver spawned its
# orchestrator in the BACKGROUND and ended its own headless turn early,
# leaving a half-born local `feat/issue-N-*` branch with no commits/push/PR
# while the ledger recorded a phantom `result=exit rc=0` and census read the
# local branch as in_flight forever, silently starving that issue; (2) a
# driver killed mid-flight AFTER committing gates-green work but BEFORE
# pushing — a naive "delete any debris branch" fix would have DESTROYED that
# finished work (recovered manually as PR #117 for issue #107). The fix:
# after every `advance issue=N` driver exits (skipping timeouts/spawn-errors,
# which have no work product to check yet), verify_and_classify_post_exit
# queries GitHub for an open PR on that issue's branch, corrects
# `result=exit rc=0` to `result=phantom rc=0` when none exists, and calls
# classify_debris (pure git, no network) to tell an `empty` branch (safe to
# delete — case 1 above) apart from `publishable`/`half-done` (real work,
# NEVER deleted — case 2 above). Only the `empty`+no-PR case is destructive.
#
# DRIVER LIFETIME DECOUPLED FROM THE DAEMON (issue #119): the DRIVER
# CONTAINMENT setup above still leaves a driver living inside the DAEMON's
# own cgroup — `setsid` gives it an independent process *group*, but a
# process group is not a cgroup, and systemd's default `KillMode=control-group`
# kills the whole cgroup (driver included) whenever the daemon unit stops, be
# it a `systemctl --user restart`, a `Restart=always` crash-bounce, a host
# reboot/sleep, or `wsl --shutdown`. Evidence 2026-07-14/15: five of six
# drivers died ledger-less this way. The fix: when `systemd-run` is on PATH,
# `run_driver` spawns each driver as its OWN transient `--user` unit
# (`pr-loop-driver-<slug>--issue<N>`/`pr-loop-driver-<slug>--pr<N>`/
# `pr-loop-driver-<slug>--cifix-pr<N>`/`pr-loop-driver-<slug>--rebase-pr<N>`/
# `pr-loop-driver-<slug>--resume-issue<N>`, derived from the verdict; <slug> is
# this repo's own slug, see driver_unit_name below — issue #227: TWO loops for
# TWO different repos can share one Unix user, each with its OWN daemon unit
# but the SAME systemd --user manager, so the slug is what keeps one daemon
# from reattaching to/ledgering/halting the OTHER repo's drivers. The
# slug/shape boundary is a DOUBLE hyphen ("--"), not a single one (issue #227
# review, second pass) — see driver_unit_name's own comment for why a single
# hyphen was ambiguous and the double hyphen fixes it for good.)
# via `systemd-run --user --wait --collect --unit=... -p RuntimeMaxSec=<LOOP_DRIVER_TIMEOUT>`.
# The driver's real parent becomes the user manager — it lives in ITS OWN
# scope, independent of the daemon's cgroup — so a daemon restart/crash kills
# only the daemon's own `systemd-run --wait` waiter (a disposable client that
# blocks and relays the exit code), never the driver itself. `RuntimeMaxSec`
# (a systemd time-span, e.g. `90m`) replaces the `timeout` wrapper as the hard
# wall-clock ceiling, enforced by the user manager instead of the daemon, so
# an orphaned driver still has a real ceiling even if the daemon never comes
# back. When `systemd-run` is NOT on PATH (legacy-cron / non-systemd
# environments), `run_driver` falls back to the exact `setsid timeout
# --kill-after=30s ...` spawn documented above — unchanged. Both paths feed
# the SAME rc into the SAME ledger/verify code below; only the spawn+wait
# step branches. `main()` also re-attaches to any `pr-loop-driver-*` unit
# still active at startup (left running by a now-dead daemon) instead of
# ticking — see reattach_orphaned_drivers() — and `loop-census.sh` refuses to
# ADVANCE an issue whose driver unit is currently active. Ops helper:
# `.claude/scripts/loop-halt.sh` stops one/all/everything by hand.
#
# POST-REVIEW HARDENING (issue #119, second pass) — three gaps in the above:
#   (1) rc NORMALIZATION: `systemd-run --wait` relays `143` (128+SIGTERM) for
#       a unit killed by hitting its `RuntimeMaxSec` ceiling — NOT GNU
#       timeout's `124`/`137`. Left unnormalized, the `case "$rc" in 124|137)`
#       classification below never matches on the systemd path, so a real
#       timeout got ledgered as a plain `result=exit rc=143` AND wrongly
#       routed into `verify_and_classify_post_exit` (which deliberately skips
#       124/137/127 — a killed driver has no work product to verify yet).
#       `run_driver` now queries the unit's own `Result` property right after
#       `wait` returns and normalizes rc to 124 when it reads `timeout`, so
#       both spawn paths converge on the identical downstream classification.
#   (2) SPAWN/CONNECT FAILURE: branch selection was presence-based
#       (`command -v systemd-run`), not reachability-based — on a systemd host
#       where the `--user` bus is unreachable (classic cron with no
#       XDG_RUNTIME_DIR/session, or the user manager not running/lingering),
#       `systemd-run --user --wait` fails to connect with no fallback, and the
#       driver never spawns at all. `run_driver` now has the wrapped command
#       touch a start-marker file as its very first action; if that marker
#       never appears after `wait` returns, the driver never actually started
#       under the unit (a spawn/connect failure, not a genuine driver exit),
#       and `run_driver` falls through to the exact setsid+timeout fallback so
#       the driver still actually runs, exactly once.
#   (3) UNIT NAME COLLISION: a deterministic unit name can collide with a
#       lingering `failed` unit from a previous run (invisible to
#       `--state=active` reattach/census checks). `run_driver` now runs
#       `systemctl --user reset-failed <unit>` (best-effort, ignored on
#       failure) immediately before every spawn — the #2 fallback above still
#       catches this failure mode even if a stale unit somehow survives that.
#
# Env:
#   LOOP_MODEL                   model for the driver (default sonnet; read by loop-event.sh)
#   GATES_FILE                   adapter override, passed straight through the environment
#                                 (self-hosting: self/gates.json)
#   LOOP_DRIVER_TIMEOUT          wall-clock cap per driver (default 90m); becomes
#                                 systemd-run's `-p RuntimeMaxSec=` when systemd-run
#                                 is on PATH, else `timeout`'s duration (issue #119)
#   LOOP_DAEMON_SLEEP_FAST/WATCH/IDLE/FALLBACK   override the adaptive-sleep seconds (test hook)
#   LOOP_DAEMON_MAX_ITERATIONS   bound the forever loop; 0 = unbounded (test/debug hook)
#   LOOP_REATTACH_POLL_SECONDS   poll interval while re-attaching to an orphaned
#                                 driver unit at startup (default 5; issue #119 pt 3)
#   CLAUDE_CODE_PRINT_BG_WAIT_CEILING_MS   forced to 0 for the driver spawn (issue #111 pt 4)
#                                 unless the caller already set it — fail-fast on a
#                                 backgrounded driver instead of a silent half-completion.
#                                 Passed into the transient unit's own environment via
#                                 `--setenv` when spawned through systemd-run (issue #119).
#
# Sourcing this file (rather than executing it) has ZERO side effects — every
# function below only runs when called, and `main` only runs when this file
# is executed directly (the BASH_SOURCE guard at the bottom). This is what
# loop-daemon.test.sh relies on to unit-test cadence_to_sleep_seconds and
# ledger_line without spinning up the real forever loop.
set -uo pipefail

# Two-root derivation (issue #63): script_dir = sibling scripts, root = consumer project.
# shellcheck source=resolve-roots.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/resolve-roots.sh"

state_dir="$root/.claude/state"
ledger="$state_dir/loop-runs.log"

# --- repo slug (issue #227) --------------------------------------------------
# Two loops (e.g. reCode and reDeploy) can run under ONE Unix user, each with
# its own daemon unit (pr-loop-<slug>.service, installed by arm-loop.sh) but
# ALL sharing the SAME systemd --user manager. Before this fix, driver unit
# names carried only the verdict shape + number ("pr-loop-driver-issue42")
# with NO repo identity, and list_active_driver_units globbed
# "pr-loop-driver-*" across the whole user manager -- so daemon B could
# reattach to / wait-for / ledger daemon A's driver, and loop-halt.sh
# --drivers/--all could stop the OTHER repo's drivers outright. The fix:
# thread the same repo slug arm-loop.sh already derives for the DAEMON unit
# name (repo dir name, lowercased, sanitized to [a-z0-9-]) into every DRIVER
# unit name too, and scope reattach/ledger matching to units carrying THIS
# repo's slug. Exact copy of arm-loop.sh's own derivation (that script runs
# standalone, outside the sandbox, and does not source resolve-roots.sh, so
# it cannot be shared via a sourced function here) -- keep both in sync by
# hand if either ever changes. loop-halt.sh carries its own identical copy
# (as a `repo_slug()` function) for the same reason.
repo_slug="$(basename "$root" | tr '[:upper:]' '[:lower:]' | tr -c 'a-z0-9-' '-' | sed -E 's/-+/-/g; s/^-|-$//g')"

log() { printf '%s loop-daemon: %s\n' "$(date -u +%FT%TZ)" "$*" >&2; }

# --- adaptive sleep: parse the census `cadence=FAST|WATCH|IDLE cron=<expr>` line ---
# $1 = any text to scan (typically loop-event.sh's full stdout, which passes
# loop-tick.sh's `cadence=...` line straight through). Prints seconds to sleep.
cadence_to_sleep_seconds() {
  local out="${1:-}"
  local cadence
  cadence="$(printf '%s\n' "$out" | sed -n 's/^cadence=\([A-Z]*\).*/\1/p' | tail -1)"
  case "$cadence" in
    FAST)  echo "${LOOP_DAEMON_SLEEP_FAST:-60}" ;;
    WATCH) echo "${LOOP_DAEMON_SLEEP_WATCH:-300}" ;;
    IDLE)  echo "${LOOP_DAEMON_SLEEP_IDLE:-900}" ;;
    *)     echo "${LOOP_DAEMON_SLEEP_FALLBACK:-300}" ;;
  esac
}

# --- run ledger ---------------------------------------------------------------
# $1=pgid $2=session_id (may be empty -> printed as "unknown") $3=verdict
# (e.g. "advance issue=42") $4=ts(ISO8601) $5=extra (optional, e.g.
# "result=exit rc=0" / "result=timeout rc=124") appended verbatim if non-empty.
ledger_line() {
  local pgid="$1" session="$2" verdict="$3" ts="$4" extra="${5:-}"
  local line="pid=$pgid session=${session:-unknown} verdict=$verdict ts=$ts"
  [ -n "$extra" ] && line="$line $extra"
  printf '%s\n' "$line"
}

append_ledger() {
  mkdir -p "$state_dir"
  ledger_line "$@" >> "$ledger"
}

# --- claude-on-PATH resolution (daemon/service environments lack nvm) --------
ensure_claude_on_path() {
  if ! command -v claude >/dev/null 2>&1; then
    export NVM_DIR="${NVM_DIR:-$HOME/.nvm}"
    # shellcheck disable=SC1091
    [ -s "$NVM_DIR/nvm.sh" ] && . "$NVM_DIR/nvm.sh" >/dev/null 2>&1
  fi
  command -v claude >/dev/null 2>&1
}

# --- extract a session_id out of a --output-format json driver transcript ----
# Deliberately grep/sed, not `node -e ...`: a daemon/service environment that
# needed ensure_claude_on_path's nvm fallback to find `claude` may still not
# have `node` itself resolvable the same way (and re-sourcing nvm a second
# time here would re-prepend nvm's bin dir onto PATH, risking it shadowing an
# already-resolved non-nvm `claude`). Covers both the documented single-object
# `--output-format json` shape and a JSONL stream (last match wins either way).
extract_session_id() {
  local out_file="$1"
  [ -f "$out_file" ] || return 0
  grep -o '"session_id"[[:space:]]*:[[:space:]]*"[^"]*"' "$out_file" 2>/dev/null \
    | tail -1 \
    | sed -E 's/.*"session_id"[[:space:]]*:[[:space:]]*"([^"]*)".*/\1/'
}

# --- map a local branch name -> its worktree's absolute path, if any --------
# Same idea as worktree-cleanup.sh's own worktree_for_branch, but deliberately
# pure bash/git — NOT node — parsing `git worktree list --porcelain`'s
# blank-line-separated records. This mirrors extract_session_id's own
# grep/sed-not-node rule above: a daemon/service environment that needed
# ensure_claude_on_path's nvm fallback to find `claude` may still not have
# `node` resolvable, and this runs unconditionally on every advance driver
# exit (unlike worktree-cleanup.sh, which only runs after a successful gh
# merge where node was already required). Prints nothing (not an error) when
# the branch has no worktree.
worktree_for_branch() {
  local want="$1" path="" branch="" line
  while IFS= read -r line; do
    case "$line" in
      "worktree "*) path="${line#worktree }" ;;
      "branch refs/heads/"*) branch="${line#branch refs/heads/}" ;;
      "")
        if [ -n "$path" ] && [ "$branch" = "$want" ]; then
          printf '%s' "$path"
          return 0
        fi
        path="" branch=""
        ;;
    esac
  done < <(git -C "$root" worktree list --porcelain 2>/dev/null; printf '\n')
}

# --- debris classifier (issue #111 pt 2) -------------------------------------
# $1=branch $2=worktree_dir (may be empty/nonexistent). PURE SHELL, NETWORK
# FREE — only `git` against the local repo. Echoes exactly one of:
#   absent       branch doesn't exist at all in the relevant repo (nothing to
#                classify)
#   empty        no commits ahead of main AND worktree clean/absent — safe to
#                delete (the #91/#92 half-born-branch case)
#   publishable  commits ahead of main AND worktree clean — real work, a PR
#                should exist or be opened for it, NEVER delete
#   half-done    commits ahead but the worktree is dirty (uncommitted work),
#                OR ahead=0 with a dirty worktree — resumable, NEVER delete
#
# Repo context: when $2 is a real directory it's used as the git context for
# BOTH the branch-existence/ahead-count check and the dirty check (a linked
# worktree shares refs/objects with its parent repo, so this works whether
# $2 is a genuine `git worktree add` checkout or a standalone repo — the
# latter is what loop-daemon.test.sh uses to unit-test this function in full
# isolation from the real project's own git state). Falls back to the
# daemon's own $root only when no worktree dir was given/found.
#
# NOTE (documented assumption): the issue asked for a per-branch events.jsonl
# gates/review signal to distinguish "publishable" more precisely. This repo's
# events.jsonl (log-event.sh) is a single GLOBAL, size-capped, rotating log —
# there is no per-branch event trail to inspect. So "publishable" here is
# "commits ahead of main + clean worktree", full stop; a finer-grained
# gates/review-verified signal is left for a follow-up if it's ever needed.
classify_debris() {
  local branch="$1" wt="${2:-}"
  local repo="$root"
  [ -n "$wt" ] && [ -d "$wt" ] && repo="$wt"

  if ! git -C "$repo" rev-parse --verify --quiet "refs/heads/$branch" >/dev/null 2>&1; then
    echo "absent"
    return 0
  fi

  local ahead
  ahead="$(git -C "$repo" rev-list --count "main..$branch" 2>/dev/null || echo 0)"
  [ -n "$ahead" ] || ahead=0

  local dirty=0
  if [ -n "$wt" ] && [ -d "$wt" ]; then
    [ -n "$(git -C "$wt" status --porcelain 2>/dev/null)" ] && dirty=1
  fi

  if [ "$ahead" -eq 0 ] && [ "$dirty" -eq 0 ]; then
    echo "empty"
  elif [ "$ahead" -gt 0 ] && [ "$dirty" -eq 0 ]; then
    echo "publishable"
  else
    echo "half-done"
  fi
}

# --- post-exit verification + ledger honesty (issue #111 pt 1) --------------
# $1=verdict $2=rc $3=extra (the "result=... rc=N" string run_driver already
# built). Echoes the (possibly augmented/replaced) extra string the ONE
# ledger line should carry instead — never appends a second ledger line.
#
# Only applies to `advance issue=N` verdicts with a non-timeout/non-spawn-error
# rc (124/137/127 pass $3 straight through unchanged: a killed/never-spawned
# driver has no work product to verify yet). `feedback pr=N`, `comment-fix
# pr=N`, `ci-fix pr=N`, and `rebase pr=N` verdicts are DELIBERATELY excluded
# too (fall straight into the `*` pass-through arm below) — all four push
# commits onto an EXISTING PR branch rather than creating a new local
# `feat/issue-N-*` one, so there is no freshly-created branch/worktree for
# this debris check to classify; the PR
# itself already existed before the driver ran. All GitHub access goes through
# bot-gh.sh; a failed/offline/empty query degrades to appending `verify=skipped`
# — it NEVER falsely declares `result=phantom`, and NEVER deletes anything, on
# a network hiccup. classify_debris (pure git) still runs regardless of
# network reachability.
#
# `resume issue=N` (issue #98/#154) is ALSO deliberately excluded here (falls
# into the same `*` pass-through arm) — DO NOT "fix" this by adding it to the
# advance arm. A resume driver continues an EXISTING, possibly half-done local
# `feat/issue-N-*` branch left by a PRIOR stalled driver; running this debris
# check against it could misclassify genuine in-progress work as `empty` and
# delete it out from under the resume driver. Unlike feedback/ci-fix/rebase
# (which never even create a local branch — they push straight onto an
# existing PR's branch), resume's branch predates this run but is exactly the
# kind of half-finished work classify_debris's `half-done`/`publishable`
# outcomes are meant to protect, never destroy.
verify_and_classify_post_exit() {
  local verdict="$1" rc="$2" extra="$3"

  case "$verdict" in
    "advance issue="*) : ;;
    *) printf '%s' "$extra"; return 0 ;;
  esac
  case "$rc" in
    124|137|127) printf '%s' "$extra"; return 0 ;;
  esac
  local n="${verdict#advance issue=}"
  case "$n" in
    *[!0-9]*|'') printf '%s' "$extra"; return 0 ;;
  esac

  # Local branch for this issue, if any — there may be none (e.g. the driver
  # never even reached `git checkout -b`). `git branch --list` prefixes the
  # CURRENTLY CHECKED OUT branch with "* " and any branch checked out in a
  # DIFFERENT linked worktree with "+ " (this is exactly that case — the
  # driver's own worktree has it checked out) — strip both markers, same as
  # worktree-cleanup.sh's own `git branch --merged` parsing does.
  local branch
  branch="$(git -C "$root" branch --list "feat/issue-$n-*" 2>/dev/null | sed 's/^[*+ ]*//' | head -1)"

  # Query GitHub for an OPEN PR whose head branch matches feat/issue-N-* —
  # this works whether or not a LOCAL branch still exists (the driver may
  # have pushed + opened a PR from a worktree already cleaned up elsewhere).
  local gh_out gh_rc pr_num=""
  gh_out="$(bash "$script_dir/bot-gh.sh" pr list --state open --json number,headRefName \
    --jq ".[] | select(.headRefName | test(\"^feat/issue-$n-\")) | .number" 2>/dev/null)"
  gh_rc=$?

  if [ "$gh_rc" -ne 0 ]; then
    # offline/failure: degrade gracefully — never falsely declare phantom,
    # never delete on a network hiccup.
    printf '%s verify=skipped' "$extra"
    return 0
  fi
  pr_num="$(printf '%s\n' "$gh_out" | head -1)"

  local out="$extra"
  if [ -n "$pr_num" ]; then
    out="$out pr=$pr_num"
  elif [ "$rc" -eq 0 ]; then
    # rc=0 with NO open PR: the naive "result=exit rc=0" would be a phantom
    # success (issue #111 pt 1) — the driver ended cleanly without its work
    # product ever landing on GitHub. Correct the record, don't just append.
    out="$(printf '%s' "$out" | sed -E 's/result=exit/result=phantom/')"
  fi

  if [ -n "$branch" ]; then
    local wt state
    wt="$(worktree_for_branch "$branch")"
    state="$(classify_debris "$branch" "$wt")"
    out="$out debris=$state"

    case "$state" in
      empty)
        # The ONLY destructive path (case A) — provably no commits, no dirty
        # worktree, no open PR. Case B/C (publishable/half-done) are NEVER
        # touched here (deferred publish / resumable, respectively).
        if [ -z "$pr_num" ]; then
          if [ -n "$wt" ]; then
            git -C "$root" worktree remove --force "$wt" 2>/dev/null || true
          fi
          if git -C "$root" branch -D "$branch" >/dev/null 2>&1; then
            out="$out action=deleted"
            log "post-exit debris cleanup: deleted empty local branch/worktree for issue #$n ($branch)"
          fi
        fi
        ;;
      half-done)
        out="$out resumable"
        ;;
      *)
        : # publishable/absent: recorded via debris=$state above, nothing else to do
        ;;
    esac
  fi

  printf '%s' "$out"
}

# --- transient systemd unit naming (issue #119 pt 1; issue #96 pt ci-fix;
# issue #96 part 2 pt comment-fix; issue #96 part 3 pt rebase; issue #98/#154
# pt resume; issue #227 pt repo slug; issue #227 review, second pass: DOUBLE
# hyphen slug/shape separator) -------------------------------------------
# $1=verdict -> "pr-loop-driver-<slug>--issue<N>" for "advance issue=N",
# "pr-loop-driver-<slug>--pr<N>" for "feedback pr=N", "pr-loop-driver-<slug>--cifix-pr<N>"
# for "ci-fix pr=N", "pr-loop-driver-<slug>--commentfix-pr<N>" for
# "comment-fix pr=N", "pr-loop-driver-<slug>--rebase-pr<N>" for "rebase pr=N", or
# "pr-loop-driver-<slug>--resume-issue<N>" for "resume issue=N", where <slug> is
# this daemon's own $repo_slug (derived above). Used both to SPAWN the unit
# (run_driver) and, in reverse (verdict_from_unit_name below), to recover the
# verdict from a unit already running when this daemon process starts up
# (reattach_orphaned_drivers) — the two must stay exact inverses of each
# other. ci-fix, comment-fix, rebase, and resume EACH get their OWN distinct
# unit name (none reuses "pr-loop-driver-<slug>--pr<N>", and resume does NOT
# reuse the advance shape "pr-loop-driver-<slug>--issue<N>" either — a resume
# driver continues an EXISTING branch with partial work, not a fresh advance,
# so reusing that name would risk colliding with a genuine advance driver on
# reattach) so a feedback driver, a comment-fix driver, a ci-fix driver, a
# rebase driver, and a resume driver on the SAME PR/issue can never collide in
# naming or reattach — the verdict precedence (feedback > comment-fix > ci-fix
# > rebase) makes more than one of these firing for the same PR in the SAME
# tick impossible, but a driver from a PRIOR tick could still be finishing up
# while a LATER tick, after that reaction was addressed, dispatches a
# DIFFERENT kind of driver for the identical PR/issue number; distinct unit
# names keep those spawns/reattaches from ever being confused with each other.
# "pr-loop-driver-<slug>--rebase-pr<N>" cannot collide with the plain
# "pr-loop-driver-<slug>--pr<N>" shape either: the literal string immediately
# following the common "pr-loop-driver-<slug>--" prefix is "rebase-pr" vs bare
# "pr", so neither is ever a prefix of the other, and the same holds against
# the "cifix-pr"/"commentfix-pr" shapes. "pr-loop-driver-<slug>--resume-issue<N>"
# cannot collide with "pr-loop-driver-<slug>--issue<N>" either: the literal
# string immediately following "pr-loop-driver-<slug>--" is "resume-issue" vs
# bare "issue", so neither is ever a prefix of the other. The <slug> ITSELF
# can never introduce a NEW collision among these six shapes either: every
# comparison above only concerns the literal text AFTER the fixed
# "pr-loop-driver-<slug>--" prefix, which is identical and constant across all
# six for a given daemon — inserting the slug shifts where that prefix ends,
# but never changes what follows it for one shape vs another.
#
# WHY THE SEPARATOR IS A DOUBLE HYPHEN, NOT A SINGLE ONE (issue #227 review,
# second pass — the actual defect this fix addresses): with a single hyphen,
# "pr-loop-driver-<slug>-<shape><N>", the slug/shape boundary is AMBIGUOUS
# whenever a shape keyword itself contains a hyphen ("rebase-pr", "cifix-pr",
# "commentfix-pr", "resume-issue") — a DIFFERENT repo's slug can swallow part
# of that keyword and still land on an identical byte string. Concretely: our
# slug "a" running a "rebase pr=5" driver produced (under the single-hyphen
# scheme) "pr-loop-driver-a-rebase-pr5"; a totally unrelated repo slugged
# "a-rebase" running a plain "feedback pr=5" driver ALSO produced
# "pr-loop-driver-a-rebase-pr5" — character-for-character the same unit name
# for two different repos' two different verdicts. No amount of remainder
# validation on either side can ever disambiguate two identical strings; the
# single-hyphen separator itself was the bug. The fix: an extra literal "-"
# between <slug> and <shape>. This closes the gap because of what $repo_slug
# (derived above: lowercase, every run of non-[a-z0-9-] squeezed to a single
# "-", then leading/trailing "-" trimmed) can PROVABLY never produce — it can
# never contain "--" (repeated hyphens are squeezed to one by the `sed -E
# 's/-+/-/g'` step) and can never start or end with "-" (trimmed by the same
# sed's `s/^-|-$//g`). So the literal "--" immediately following <slug> in
# "pr-loop-driver-<slug>--" can ONLY be the inserted separator — it is
# IMPOSSIBLE for it to be two hyphens that were already part of the slug
# itself, or a slug-final hyphen followed by a shape-initial one (the slug
# never ends in "-"). That makes stripping the literal prefix
# "pr-loop-driver-<slug>--" completely unambiguous: whatever comes after it is
# exactly the <shape><N> text, never a fragment of the slug. Re-examine the
# "a" vs "a-rebase" case under this fix: our own unit is now
# "pr-loop-driver-a--rebase-pr5" (slug "a", separator "--", shape
# "rebase-pr5"); the foreign repo's is "pr-loop-driver-a-rebase--pr5" (slug
# "a-rebase", separator "--", shape "pr5") — two different strings, no
# collision. This file's own repo_slug derivation line (near the top) and
# arm-loop.sh's identical copy are what this whole argument rests on; if
# either one is ever changed to allow "--" or a trailing "-" through, this
# proof breaks and must be revisited.
#
# A DIFFERENT repo's daemon (a different <slug>) is NOT automatically immune
# from collision just because its unit names carry a different prefix
# (issue #232 review finding, still relevant on TOP of the double-hyphen fix
# above): even with "--" as the separator, after stripping OUR OWN
# "pr-loop-driver-<slug>--" prefix the remainder must still be validated, not
# just globbed, because a foreign unit could in principle carry a remainder
# that only PARTIALLY looks like one of our six shapes (e.g. a shape keyword
# followed by non-digit garbage) — the double hyphen rules out the slug/shape
# BOUNDARY ever being ambiguous, but it says nothing about the TEXT after that
# boundary being well-formed. What guarantees no misparse is
# verdict_from_unit_name's STRICT remainder validation (every arm requires an
# exact `<shape-keyword><digits>` match, digits non-empty and digits-only,
# after stripping the prefix): the foreign unit's ENTIRE text after our own
# "pr-loop-driver-<slug>--" prefix must be exactly one of our six shape
# keywords immediately followed by a run of digits and nothing else, or it is
# correctly rejected. See verdict_from_unit_name's own comment below for the
# full argument, and loop-halt.sh's `driver_unit_remainder_ok` for the
# identical reasoning applied to the ops-CLI side of this same fix.
driver_unit_name() {
  case "$1" in
    "advance issue="*)     printf 'pr-loop-driver-%s--issue%s' "$repo_slug" "${1#advance issue=}" ;;
    "resume issue="*)      printf 'pr-loop-driver-%s--resume-issue%s' "$repo_slug" "${1#resume issue=}" ;;
    "comment-fix pr="*)    printf 'pr-loop-driver-%s--commentfix-pr%s' "$repo_slug" "${1#comment-fix pr=}" ;;
    "ci-fix pr="*)         printf 'pr-loop-driver-%s--cifix-pr%s' "$repo_slug" "${1#ci-fix pr=}" ;;
    "rebase pr="*)         printf 'pr-loop-driver-%s--rebase-pr%s' "$repo_slug" "${1#rebase pr=}" ;;
    "feedback pr="*)       printf 'pr-loop-driver-%s--pr%s' "$repo_slug" "${1#feedback pr=}" ;;
    *)                     printf 'pr-loop-driver-%s--unknown' "$repo_slug" ;;
  esac
}

# --- reverse of driver_unit_name: unit name -> verdict (issue #119 pt 3;
# issue #227 pt repo slug; issue #232 review pt prefix-overlap collision;
# issue #227 review, second pass: DOUBLE hyphen slug/shape separator) -------
# Prints nothing (not an error) for a unit name that doesn't carry THIS
# daemon's own "pr-loop-driver-$repo_slug--" prefix, or that carries it but
# doesn't match the expected shape after it — reattach_orphaned_drivers skips
# those rather than guessing (a unit NOT carrying our prefix belongs to a
# different repo's daemon, or is a legacy pre-slug unit; both are handled
# separately by reattach_orphaned_drivers via verdict_from_legacy_unit_name).
# Slugs MAY contain hyphens themselves (arm-loop.sh's sanitization collapses
# runs of non-[a-z0-9-] into "-" but does not forbid "-" itself), so this
# strips the KNOWN, exact "pr-loop-driver-$repo_slug--" prefix as one literal
# string rather than splitting on hyphens positionally — a slug like
# "my-repo" must not be confused with a plain "my" slug plus a leftover
# "repo-" fragment.
#
# WHY "--" (DOUBLE hyphen), NOT "-": this is the actual fix, not just
# defense-in-depth (issue #227 review, second pass — a real defect, not a
# hypothetical). With a single hyphen as the slug/shape separator, the
# boundary between <slug> and <shape> is AMBIGUOUS whenever a shape keyword
# itself contains a hyphen ("rebase-pr", "cifix-pr", "commentfix-pr",
# "resume-issue"): our slug "a" running "rebase pr=5" produced
# "pr-loop-driver-a-rebase-pr5", and a totally unrelated repo slugged
# "a-rebase" running plain "feedback pr=5" ALSO produced
# "pr-loop-driver-a-rebase-pr5" — the identical string for two different
# repos' two different verdicts, with no remainder-validation rule able to
# tell them apart (both names are, individually, perfectly well-formed). The
# fix inserts a second literal "-" right after <slug>, and that boundary is
# PROVABLY unambiguous: $repo_slug (see its derivation above — lowercase,
# every run of non-[a-z0-9-] squeezed to one "-" via `sed -E 's/-+/-/g'`, then
# `s/^-|-$//g` trims any leading/trailing "-") can NEVER itself contain "--"
# and can NEVER start or end with "-". So the literal "--" immediately after
# <slug> in "pr-loop-driver-<slug>--" can only be the INSERTED separator — it
# is structurally impossible for those two hyphens to be hyphens that were
# already part of the slug, or a slug-trailing "-" plus a shape-leading one.
# Stripping "pr-loop-driver-$repo_slug--" as one literal string is therefore
# unambiguous: whatever remains is exactly the <shape><N> text, never a
# fragment of some other repo's slug. Re-run the "a" vs "a-rebase" example
# under this fix: our own unit becomes "pr-loop-driver-a--rebase-pr5" (slug
# "a" + "--" + "rebase-pr5"); the foreign repo's becomes
# "pr-loop-driver-a-rebase--pr5" (slug "a-rebase" + "--" + "pr5") — two
# different strings, collision gone.
#
# PREFIX-OVERLAP COLLISION (issue #232 review finding) — still checked ON TOP
# of the double-hyphen fix above, as defense-in-depth for the text AFTER the
# now-unambiguous boundary: a bare prefix match on "$prefix"* alone does not
# prove the remainder is well-formed. After stripping OUR OWN
# "pr-loop-driver-$repo_slug--" prefix, a foreign unit's remainder might still
# only PARTIALLY resemble one of our six shapes (e.g. a shape keyword followed
# by non-digit garbage, like "proj-issue5" under the bare shell glob `pr*`,
# which only checks the leading two characters "pr" and would wrongly produce
# "feedback pr=oj-issue5" if that were the only check). The fix, mirrored
# exactly from verdict_from_legacy_unit_name's own digit-validation below:
# every arm strips its literal shape keyword from the remainder and then
# REQUIRES what's left to be a non-empty, all-digit <N> (`case ... in
# ''|*[!0-9]*) return 0`). This guarantees the foreign unit's FULL post-prefix
# text must be exactly one of our six literal shape keywords followed by
# digits and nothing else to be accepted at all — i.e. the foreign unit name
# would have to be character-for-character identical to a name OUR OWN
# driver_unit_name could have produced, which (given the double-hyphen
# boundary proof above) requires the foreign repo's slug to equal $repo_slug
# exactly, i.e. it is not actually a different repo at all (see loop-halt.sh's
# `stop_all_drivers`/`driver_unit_remainder_ok` for the identical argument
# applied to the ops-CLI side of this same fix).
#
# Order of arms below: `resume-issue*` before `issue*`, and
# `cifix-pr*`/`commentfix-pr*`/`rebase-pr*` before the bare `pr*` — mirrors
# verdict_from_legacy_unit_name's own arm order for the identical shape set,
# even though (as documented there) none of these six shapes can ever shadow
# another regardless of order (no shape's literal keyword is a prefix of a
# different shape's keyword) — keeping the order identical just keeps the two
# functions visually easy to diff against each other.
verdict_from_unit_name() {
  local unit="${1%.service}"
  local prefix="pr-loop-driver-$repo_slug--"
  case "$unit" in
    "$prefix"*) : ;;
    *) return 0 ;;
  esac
  local rest="${unit#"$prefix"}" n
  case "$rest" in
    resume-issue*)  n="${rest#resume-issue}"
      case "$n" in ''|*[!0-9]*) return 0 ;; esac
      printf 'resume issue=%s' "$n" ;;
    issue*)         n="${rest#issue}"
      case "$n" in ''|*[!0-9]*) return 0 ;; esac
      printf 'advance issue=%s' "$n" ;;
    cifix-pr*)      n="${rest#cifix-pr}"
      case "$n" in ''|*[!0-9]*) return 0 ;; esac
      printf 'ci-fix pr=%s' "$n" ;;
    commentfix-pr*) n="${rest#commentfix-pr}"
      case "$n" in ''|*[!0-9]*) return 0 ;; esac
      printf 'comment-fix pr=%s' "$n" ;;
    rebase-pr*)     n="${rest#rebase-pr}"
      case "$n" in ''|*[!0-9]*) return 0 ;; esac
      printf 'rebase pr=%s' "$n" ;;
    pr*)            n="${rest#pr}"
      case "$n" in ''|*[!0-9]*) return 0 ;; esac
      printf 'feedback pr=%s' "$n" ;;
    *)              : ;;
  esac
}

# --- legacy (pre issue #227, unslugged) unit name -> verdict ----------------
# Old shape, with NO repo slug at all: "pr-loop-driver-issue<N>",
# "pr-loop-driver-pr<N>", "pr-loop-driver-cifix-pr<N>",
# "pr-loop-driver-commentfix-pr<N>", "pr-loop-driver-rebase-pr<N>",
# "pr-loop-driver-resume-issue<N>" — exactly the shapes driver_unit_name
# produced before this fix. reattach_orphaned_drivers only calls this for a
# unit that did NOT match our own "pr-loop-driver-$repo_slug--" prefix, and
# only ADOPTS the result when count_registered_repos reports exactly one
# registered repo on this Unix user (the migration rule from issue #227 — an
# unslugged unit carries no repo identity, so it is only safe to assume it's
# ours when there is no OTHER repo it could possibly belong to).
#
# The trailing digit-run check on $rest in every arm below is the thing that
# keeps this from misfiring on a DIFFERENT repo's SLUGGED unit whose slug
# happens to start with one of these literal fragments — e.g. a slug "prod"
# produces "pr-loop-driver-prod--issue99", which (after NOT matching our own
# prefix) would otherwise satisfy the bare `pr-loop-driver-pr*` shell glob
# below (its remainder "od--issue99" starts with nothing the glob itself
# checks) were it not for this digit validation rejecting the non-numeric
# "od--issue99" remainder outright. Order mirrors verdict_from_unit_name's own
# (cifix-pr/commentfix-pr/rebase-pr/resume-issue before the bare pr*/issue*
# shapes) for the identical disambiguation reason documented there.
#
# NEW-STYLE ("--") vs LEGACY (no slug at all) NEVER CROSS-PARSE (issue #227
# review, second pass): a new-style unit's text right after "pr-loop-driver-"
# is always <slug>, immediately followed by the literal "--" separator before
# any shape keyword even begins. For one of the legacy arms below to match, a
# new-style unit would need <slug> itself to literally start with that arm's
# shape keyword (e.g. slug "issue" matching the `pr-loop-driver-issue*` arm)
# — possible textually, but even then $rest after stripping that arm's
# keyword still contains the "--" separator plus the real shape text (e.g.
# "--issue5" for slug "issue" running an advance driver), which is never
# all-digits and so is correctly rejected by this function's own digit check.
# The reverse direction (a genuine legacy unit mistaken for new-style) is
# equally impossible: verdict_from_unit_name's own prefix check requires an
# EXACT "pr-loop-driver-$repo_slug--" prefix, and a legacy unit's text right
# after "pr-loop-driver-" is a bare shape keyword (e.g. "issue42"), which
# cannot equal a non-empty $repo_slug followed by "--" unless $repo_slug
# itself were empty — an edge case neither this fix nor the pre-#227 code
# handles, and out of scope here.
verdict_from_legacy_unit_name() {
  local unit="${1%.service}" rest
  case "$unit" in
    pr-loop-driver-resume-issue*)  rest="${unit#pr-loop-driver-resume-issue}"
      case "$rest" in ''|*[!0-9]*) return 0 ;; esac
      printf 'resume issue=%s' "$rest" ;;
    pr-loop-driver-issue*)         rest="${unit#pr-loop-driver-issue}"
      case "$rest" in ''|*[!0-9]*) return 0 ;; esac
      printf 'advance issue=%s' "$rest" ;;
    pr-loop-driver-cifix-pr*)      rest="${unit#pr-loop-driver-cifix-pr}"
      case "$rest" in ''|*[!0-9]*) return 0 ;; esac
      printf 'ci-fix pr=%s' "$rest" ;;
    pr-loop-driver-commentfix-pr*) rest="${unit#pr-loop-driver-commentfix-pr}"
      case "$rest" in ''|*[!0-9]*) return 0 ;; esac
      printf 'comment-fix pr=%s' "$rest" ;;
    pr-loop-driver-rebase-pr*)     rest="${unit#pr-loop-driver-rebase-pr}"
      case "$rest" in ''|*[!0-9]*) return 0 ;; esac
      printf 'rebase pr=%s' "$rest" ;;
    pr-loop-driver-pr*)            rest="${unit#pr-loop-driver-pr}"
      case "$rest" in ''|*[!0-9]*) return 0 ;; esac
      printf 'feedback pr=%s' "$rest" ;;
    *) return 0 ;;
  esac
}

# --- how many repos are "registered" (armed) for this Unix user ------------
# issue #227 migration rule: a legacy (pre-slug) driver unit carries no repo
# identity, so adopting it on reattach is only safe when there is exactly ONE
# such repo -- that's the only case where "whose driver is this?" has an
# unambiguous answer. There is no separate repo registry anywhere in this
# codebase; arm-loop.sh installs exactly one PERSISTENT `pr-loop-<slug>.service`
# unit FILE per armed repo (never a transient `pr-loop-driver-*` unit, which
# this codebase always spawns via `systemd-run --collect` and so never leaves
# a unit FILE behind) -- counting those installed unit files via
# `list-unit-files` (not `list-units`, so a currently-stopped/disarmed repo
# still counts as "registered", not just a currently-running one) is the most
# faithful available equivalent of a registry in this codebase. The
# `grep -v '^pr-loop-driver-'` IS LOAD-BEARING, not merely defensive: a
# transient unit spawned via `systemd-run --collect` has no persistent unit
# FILE, but real systemd (observed on systemd 259) still lists it as a
# TRANSIENT entry in `list-unit-files` while it's active or pending GC (e.g.
# "pr-loop-driver-issue227.service transient -") — without this filter, every
# currently-active driver would inflate the registered-repo count by one,
# corrupting the exactly-one-repo migration check reattach_orphaned_drivers
# relies on. Prints 0 (not an error) when systemctl is unavailable --
# every caller already gates on `command -v systemctl` first.
count_registered_repos() {
  command -v systemctl >/dev/null 2>&1 || { printf '0'; return 0; }
  systemctl --user list-unit-files --no-legend --plain 'pr-loop-*.service' 2>/dev/null \
    | awk '{print $1}' | grep -vc '^pr-loop-driver-'
}

# --- list currently active/activating pr-loop-driver-* units ---------------
# Deliberately globs `pr-loop-driver-*` ACROSS THE WHOLE user manager, not
# just this repo's own `pr-loop-driver-$repo_slug-*` units (issue #227) --
# reattach_orphaned_drivers needs to SEE every other repo's active driver
# units too, in order to log and skip them explicitly rather than silently
# never considering them at all. The slug-based filtering (ours / a different
# repo's / legacy-unslugged) happens entirely in reattach_orphaned_drivers,
# not here. No-op (prints nothing, never fails) when systemd/`systemctl
# --user` isn't usable here — every caller of this treats an empty result as
# "nothing to re-attach to", which is exactly correct in a non-systemd
# environment.
list_active_driver_units() {
  command -v systemctl >/dev/null 2>&1 || return 0
  systemctl --user list-units --no-legend --plain --state=active,activating \
    'pr-loop-driver-*' 2>/dev/null | awk '{print $1}' | sed 's/\.service$//'
}

# --- block until a (re-attached) driver unit finishes, print its exit code --
# $1=unit. Polls `systemctl --user is-active` every LOOP_REATTACH_POLL_SECONDS
# (default 5) while the unit is still active/activating/deactivating, then
# reads back ExecMainCode/ExecMainStatus. Best-effort: a unit garbage-collected
# out from under us (--collect) before this can read it back prints "0" rather
# than guessing — the ledger's own verify_and_classify_post_exit (GitHub +
# pure-git) is what actually tells success apart from a phantom regardless.
wait_for_driver_unit() {
  local unit="$1" state
  while :; do
    state="$(systemctl --user is-active "$unit" 2>/dev/null || true)"
    case "$state" in
      active|activating|deactivating) sleep "${LOOP_REATTACH_POLL_SECONDS:-5}" ;;
      *) break ;;
    esac
  done
  local code status
  code="$(systemctl --user show -p ExecMainCode --value "$unit" 2>/dev/null || true)"
  status="$(systemctl --user show -p ExecMainStatus --value "$unit" 2>/dev/null || true)"
  case "$status" in ''|*[!0-9]*) status=0 ;; esac
  if [ "$code" = "killed" ]; then
    printf '124'
  else
    printf '%s' "$status"
  fi
}

# --- startup re-attach (issue #119 pt 3; issue #227 pt repo slug) ----------
# Called ONCE from main(), before the first run_once: a driver left running by
# a NOW-DEAD daemon process (the whole point of #119 — its lifetime is no
# longer tied to the daemon's) must never be double-spawned, and must never be
# silently forgotten either (a naive tick would just see no local branch yet
# and re-advance the same issue). Instead: find every still-active
# `pr-loop-driver-*` unit ACROSS THE WHOLE Unix user (list_active_driver_units
# deliberately doesn't filter by slug), WAIT for each unit that is OURS (or
# safely attributable to us, see below) to finish (blocking, like the
# daemon's own `systemd-run --wait` would have), then run the exact same
# post-exit verify + ledger path a fresh run_driver exit would have. A unit
# NOT ours is either (a) a different repo's SLUGGED unit — always left
# strictly alone, this daemon must never wait on/ledger/reap another repo's
# driver — or (b) a legacy (pre issue #227, unslugged) unit, adopted ONLY
# when count_registered_repos reports exactly one repo registered on this
# user (the migration rule: an unslugged unit carries no repo identity, so
# guessing whose it is is only safe when there is no OTHER repo it could
# possibly belong to). No-op when systemd/`systemctl --user` is unavailable.
reattach_orphaned_drivers() {
  command -v systemctl >/dev/null 2>&1 || return 0
  local our_prefix="pr-loop-driver-$repo_slug--"
  local unit
  while IFS= read -r unit; do
    [ -n "$unit" ] || continue
    local verdict=""
    case "$unit" in
      "$our_prefix"*)
        verdict="$(verdict_from_unit_name "$unit")"
        if [ -z "$verdict" ]; then
          log "startup re-attach: active unit '$unit' carries this repo's own slug ($repo_slug) but doesn't match the <issueN|prN|cifix-prN|resume-issueN> naming — leaving it to systemd, not re-attaching"
          continue
        fi
        ;;
      *)
        local legacy_verdict; legacy_verdict="$(verdict_from_legacy_unit_name "$unit")"
        if [ -z "$legacy_verdict" ]; then
          log "startup re-attach: active unit '$unit' does not carry this repo's slug ($repo_slug) and isn't legacy-shaped either — presumably a different repo's driver, leaving it to its own daemon"
          continue
        fi
        local n_repos; n_repos="$(count_registered_repos)"
        if [ "$n_repos" = "1" ]; then
          verdict="$legacy_verdict"
          log "startup re-attach: legacy unslugged unit '$unit' adopted ($legacy_verdict) — exactly one repo ($repo_slug) is registered on this user"
        else
          log "startup re-attach: legacy unslugged unit '$unit' left alone ($legacy_verdict) — $n_repos repos are registered on this user, cannot safely attribute it to '$repo_slug'"
          continue
        fi
        ;;
    esac
    log "startup re-attach: found active driver unit '$unit' from a previous daemon ($verdict) — waiting instead of spawning a new one"
    local rc; rc="$(wait_for_driver_unit "$unit")"
    local ts; ts="$(date -u +%FT%TZ)"
    local extra="result=exit rc=$rc"
    case "$rc" in
      124|137) extra="result=timeout rc=$rc" ;;
    esac
    # "advance issue=N" only — a "resume issue=N" verdict is deliberately
    # excluded here too (same reasoning as verify_and_classify_post_exit's own
    # guard above): its branch predates this run and may hold real half-done
    # work that must never be misclassified as debris.
    case "$verdict" in
      "advance issue="*) extra="$(verify_and_classify_post_exit "$verdict" "$rc" "$extra")" ;;
    esac
    append_ledger "unknown" "" "$verdict" "$ts" "$extra reattached=true"
    log "startup re-attach finished ($verdict): $extra reattached=true"
  done < <(list_active_driver_units)
}

# --- spawn ONE contained driver, block until it exits/times out, ledger it ---
# $1=verdict (e.g. "advance issue=42"), $2=model, $3=prompt-file (plain text).
# Returns the driver's exit code (124/137 on timeout).
run_driver() {
  local verdict="$1" model="$2" prompt_file="$3"
  local timeout_dur="${LOOP_DRIVER_TIMEOUT:-90m}"
  local ts; ts="$(date -u +%FT%TZ)"

  if ! ensure_claude_on_path; then
    log "'claude' CLI not found on PATH (nor via nvm) — cannot spawn the driver for $verdict"
    append_ledger "unknown" "" "$verdict" "$ts" "result=spawn-error rc=127"
    return 127
  fi
  if [ ! -f "$prompt_file" ]; then
    log "prompt-file '$prompt_file' does not exist — cannot spawn the driver for $verdict"
    append_ledger "unknown" "" "$verdict" "$ts" "result=spawn-error rc=2"
    return 2
  fi

  local prompt; prompt="$(cat "$prompt_file")"
  local out_file; out_file="$(mktemp "$state_dir/.loop-driver-out.XXXXXX.json")"

  log "spawning driver ($verdict, model=$model, timeout=$timeout_dur)"
  # Fail-fast spawn (issue #111 pt 4): a driver session that backgrounds its
  # own orchestrator/agents can otherwise end its headless turn "cleanly"
  # while that background work is still mid-flight — the half-born-branch
  # incident this whole file's post-exit verification exists to catch.
  # Forcing this ceiling to 0 makes a backgrounded spawn die loudly (instead
  # of half-completing) so the failure is immediate and visible, not a
  # phantom success discovered later. Still overridable by the caller's env.
  export CLAUDE_CODE_PRINT_BG_WAIT_CEILING_MS="${CLAUDE_CODE_PRINT_BG_WAIT_CEILING_MS:-0}"

  local pgid rc
  if command -v systemd-run >/dev/null 2>&1; then
    # Transient systemd unit per driver (issue #119 pt 1): the daemon's own
    # `systemd-run --wait` invocation below is a DISPOSABLE waiter — it
    # blocks and relays the unit's exit code, exactly like `wait` on a
    # backgrounded job, but the driver's actual parent is the `--user`
    # manager, not this daemon process. A daemon restart/crash kills only
    # this waiter; the driver keeps running in its own scope, unaffected.
    # --collect unloads the unit right after it stops. RuntimeMaxSec is the
    # hard wall-clock ceiling, enforced by the user manager — it replaces
    # `timeout` and, unlike `timeout`, survives even if the daemon itself
    # never comes back. --setenv threads PATH and the fail-fast bg-wait
    # ceiling into the unit's own environment: transient units do NOT inherit
    # the caller's shell environment the way a plain backgrounded child would.
    local unit; unit="$(driver_unit_name "$verdict")"
    # Post-review finding #3: clear any lingering `failed` state under this
    # exact deterministic unit name (e.g. a stale unit left behind by a prior
    # driver for the same issue/PR) BEFORE spawning — a spawn into a name
    # still occupied by a `failed` unit can otherwise hard-fail with no
    # fallback. Best-effort; a normal --collect run never leaves one behind.
    if command -v systemctl >/dev/null 2>&1; then
      systemctl --user reset-failed "$unit" >/dev/null 2>&1 || true
    fi
    log "spawning driver via transient systemd unit ($unit, RuntimeMaxSec=$timeout_dur)"
    # Post-review finding #2: a plain temp file the WRAPPED command touches as
    # its very first action, before claude itself runs. Its presence after
    # `wait` returns below is how run_driver tells "the driver process
    # genuinely started under this unit" apart from "systemd-run itself never
    # got to spawn it at all" — e.g. no reachable `--user` bus (classic cron
    # with no XDG_RUNTIME_DIR/session, or the user manager not
    # running/lingering). Both failure modes otherwise look identical: some
    # nonzero rc, no driver output, no other signal to tell them apart.
    local start_marker; start_marker="$(mktemp -u "$state_dir/.driver-started.XXXXXX")"
    # --working-directory is NOT optional: a transient --user unit defaults its
    # WorkingDirectory to $HOME, and a driver started there never loads the
    # repo's .claude/settings.local.json (bypassPermissions) — every gh call
    # then dies on "requires approval" with no approver in headless mode, and
    # the driver exits phantom. Burned 5 attempts on issue #97 (2026-07-16)
    # before this line existed. The setsid fallback below doesn't need it: a
    # plain child inherits the daemon's own cwd (the repo, per the service
    # unit's WorkingDirectory).
    systemd-run --user --wait --collect --quiet \
      --unit="$unit" \
      --working-directory="$root" \
      -p "RuntimeMaxSec=$timeout_dur" \
      --setenv="CLAUDE_CODE_PRINT_BG_WAIT_CEILING_MS=$CLAUDE_CODE_PRINT_BG_WAIT_CEILING_MS" \
      --setenv="PATH=$PATH" \
      -- bash -c 'touch "$4"; claude --model "$1" -p "$2" --output-format json >"$3" 2>"$3.stderr"' _ \
        "$model" "$prompt" "$out_file" "$start_marker" &
    pgid=$!
    wait "$pgid"
    rc=$?

    if [ ! -f "$start_marker" ]; then
      # Post-review finding #2 (continued): the driver never actually started
      # under the unit — degrade EXACTLY like the "no systemd-run on PATH"
      # branch below: fall through to setsid+timeout so the driver still
      # actually runs, exactly once, instead of silently ledgering a phantom
      # spawn/connect-error rc.
      log "systemd-run failed to spawn the driver unit '$unit' (rc=$rc, no start-marker seen) — falling back to setsid+timeout"
      setsid timeout --kill-after=30s "$timeout_dur" \
        claude --model "$model" -p "$prompt" --output-format json \
        >"$out_file" 2>"$out_file.stderr" &
      pgid=$!
      wait "$pgid"
      rc=$?
      kill -TERM -- "-$pgid" 2>/dev/null || true
    else
      rm -f "$start_marker"
      # Post-review finding #1: `systemd-run --wait` relays `143`
      # (128+SIGTERM) for a unit killed by hitting its RuntimeMaxSec ceiling —
      # NOT GNU timeout's `124`/`137`. Left unnormalized, the rc
      # classification below (`case 124|137`) never matches on this path: a
      # real timeout gets ledgered as a plain `result=exit rc=143` AND
      # wrongly routed into verify_and_classify_post_exit (which deliberately
      # skips 124/137/127 — there's no work product to verify yet on a killed
      # driver). Query the unit's own Result property (best-effort — a
      # --collect unit can already be garbage-collected by the time we ask,
      # same caveat wait_for_driver_unit documents above) to detect it and
      # normalize rc so BOTH spawn paths converge on the identical downstream
      # classification.
      if [ "$rc" -ne 0 ] && command -v systemctl >/dev/null 2>&1; then
        local systemd_result
        systemd_result="$(systemctl --user show -p Result --value "$unit" 2>/dev/null || true)"
        if [ "$systemd_result" = "timeout" ]; then
          log "systemd RuntimeMaxSec ceiling hit for $unit (rc=$rc) — normalizing to rc=124 for ledger/verify classification"
          rc=124
        fi
      fi
    fi
  else
    # Fallback (legacy-cron / non-systemd environments): setsid gives the
    # whole tree (claude + any bash children it spawns) its OWN process
    # group, independent of this daemon's own — timeout's --kill-after below
    # then has a single group to aim at. Backstop explicit group kill after
    # `wait` covers anything that outlives timeout's own signal delivery
    # (claude-code#29096: a bare SIGTERM to just the immediate child has been
    # observed to orphan bash children). NOTE: a process group is NOT a
    # cgroup — this path still dies WITH the daemon's own service cgroup on a
    # restart/crash/reboot; that's exactly the gap the systemd-run branch
    # above closes when it's available.
    setsid timeout --kill-after=30s "$timeout_dur" \
      claude --model "$model" -p "$prompt" --output-format json \
      >"$out_file" 2>"$out_file.stderr" &
    pgid=$!
    wait "$pgid"
    rc=$?
    kill -TERM -- "-$pgid" 2>/dev/null || true
  fi

  local session_id; session_id="$(extract_session_id "$out_file")"

  local extra
  case "$rc" in
    124|137) extra="result=timeout rc=$rc" ;;
    *)       extra="result=exit rc=$rc" ;;
  esac

  # Post-exit verification + debris classification (issue #111 pts 1-2) —
  # ONLY for advance verdicts with a non-timeout/non-spawn-error rc; may
  # replace `result=exit` with `result=phantom` and/or append pr=/debris=
  # fields onto the SAME extra string, so exactly one ledger line still
  # covers this whole run.
  case "$verdict" in
    "advance issue="*)
      case "$rc" in
        124|137|127) : ;;
        *) extra="$(verify_and_classify_post_exit "$verdict" "$rc" "$extra")" ;;
      esac
      ;;
  esac

  append_ledger "$pgid" "$session_id" "$verdict" "$ts" "$extra"
  log "driver finished ($verdict): $extra session=${session_id:-unknown}"
  rm -f "$out_file" "$out_file.stderr" "$prompt_file"
  return "$rc"
}

# --- one tick + (maybe) one driver spawn, sets NEXT_SLEEP as a side effect --
NEXT_SLEEP=300
run_once() {
  local out rc
  out="$(bash "$script_dir/loop-event.sh" 2>&1)"
  rc=$?
  printf '%s\n' "$out"
  NEXT_SLEEP="$(cadence_to_sleep_seconds "$out")"

  if [ "$rc" -ne 0 ]; then
    log "loop-event.sh exited $rc — not spawning a driver on a broken tick (retrying in ${NEXT_SLEEP}s)"
    return
  fi

  local action_line
  action_line="$(printf '%s\n' "$out" | sed -n 's/^loop-event: action=//p' | tail -1)"

  case "$action_line" in
    none|"")
      : # nothing actionable — no driver spawned
      ;;
    "advance issue="*|"feedback pr="*|"comment-fix pr="*|"ci-fix pr="*|"rebase pr="*|"resume issue="*)
      local model prompt_file
      model="$(printf '%s\n' "$out" | sed -n 's/^loop-event: model=//p' | tail -1)"
      model="${model:-${LOOP_MODEL:-sonnet}}"
      prompt_file="$(printf '%s\n' "$out" | sed -n 's/^loop-event: prompt-file=//p' | tail -1)"
      if [ -z "$prompt_file" ]; then
        log "action=$action_line but no prompt-file was emitted — refusing to spawn"
      else
        # A "resume issue=N" action line may carry an OPTIONAL trailing
        # " branch=<name>" (issue #98/#154) -- that's context for the PROMPT
        # only; strip it before this reaches run_driver/driver_unit_name/the
        # ledger so all three stay the bare "resume issue=N" shape, exactly
        # like every other verdict kind dispatched here.
        local driver_verdict="$action_line"
        case "$driver_verdict" in
          "resume issue="*" branch="*) driver_verdict="${driver_verdict%% branch=*}" ;;
        esac
        run_driver "$driver_verdict" "$model" "$prompt_file" || true
      fi
      ;;
    *)
      log "unrecognized loop-event action line: '$action_line' — treating as none this tick"
      ;;
  esac
}

main() {
  mkdir -p "$state_dir"
  # Resolve nvm-provisioned binaries ONCE, up front, for the whole daemon —
  # not only inside run_driver. A systemd (user) service PATH has `gh` but
  # neither `node` nor `claude`, and the tick's step scripts need node
  # (merge-ready.sh, loop-census.sh, write_tick_record): without this, ticks
  # under the service silently skip merges and tick records while polling
  # still works — a deadlock, since the only path that DID source nvm
  # (run_driver) is unreachable while an unmergeable PR keeps advance away.
  if ! ensure_claude_on_path; then
    log "warning: 'claude' not resolvable at startup (nor via nvm) — node-dependent tick steps and driver spawns will fail until PATH provides it"
    # append_ledger is pure bash (no node needed) — record the env-error even
    # though write_tick_record itself can't run without node (issue #107).
    append_ledger "unknown" "" "startup" "$(date -u +%FT%TZ)" "result=env-error"
  fi
  log "starting (LOOP_MODEL=${LOOP_MODEL:-sonnet} GATES_FILE=${GATES_FILE:-<default>} LOOP_DRIVER_TIMEOUT=${LOOP_DRIVER_TIMEOUT:-90m})"
  # Startup re-attach (issue #119 pt 3): BEFORE the first run_once, catch any
  # driver a previous (now-dead) daemon process left running as a transient
  # systemd unit — never double-spawn it, never let a fresh tick's census
  # silently forget it either. No-op when systemd/`systemctl --user` isn't
  # usable here.
  reattach_orphaned_drivers
  local iterations=0
  local max_iterations="${LOOP_DAEMON_MAX_ITERATIONS:-0}"
  while :; do
    iterations=$((iterations + 1))
    run_once
    if [ "$max_iterations" -gt 0 ] && [ "$iterations" -ge "$max_iterations" ]; then
      log "LOOP_DAEMON_MAX_ITERATIONS=$max_iterations reached — exiting (test/debug mode only; a real service loops forever)"
      break
    fi
    log "sleeping ${NEXT_SLEEP}s"
    sleep "$NEXT_SLEEP"
  done
}

# Only run the forever loop when EXECUTED, never when sourced (test hook).
if [ "${BASH_SOURCE[0]}" = "${0}" ]; then
  main "$@"
fi
