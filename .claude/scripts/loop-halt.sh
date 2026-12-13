#!/usr/bin/env bash
# loop-halt.sh — ops helper: stop one driver / all drivers / everything
# (issue #119). Companion to loop-daemon.sh's transient-systemd-unit driver
# spawn (`pr-loop-driver-<slug>--issue<N>` / `pr-loop-driver-<slug>--pr<N>`): a
# daemon restart no longer stops an in-flight driver (that is the whole point
# of #119 — its lifetime is decoupled from the daemon's), so an operator needs
# an explicit, obvious way to stop one/all/everything instead of relying on
# `systemctl --user restart pr-loop-<repo>.service` to do it as a side effect.
#
# REPO SLUG SCOPING (issue #227): two loops (e.g. reCode and reDeploy) can run
# under ONE Unix user, each with its own daemon but sharing the SAME systemd
# --user manager. `--drivers`/`--all` below only ever stop THIS repo's own
# `pr-loop-driver-<slug>--*` units (<slug> = repo_slug(), the same derivation
# arm-loop.sh uses for the daemon unit name; the `--` is a DOUBLE hyphen, see
# driver_unit_remainder_ok's comment below for why) — a different repo's
# SLUGGED driver is always left strictly alone. A legacy (pre-#227, unslugged)
# driver unit is adopted by the SAME one-registered-repo migration rule
# loop-daemon.sh's reattach_orphaned_drivers uses: stopped only when exactly
# one repo is registered on this user (see count_registered_repos below),
# otherwise left alone with a log line, since an unslugged unit carries no
# repo identity to disambiguate it by. The single-unit `issueN`/`prN`
# shorthands below are ALWAYS scoped to THIS repo's own slug too — an
# operator who wants to stop a specific unit on another repo (or a legacy
# unslugged one) can still pass its exact unit name verbatim (see the
# `pr-loop-driver-*` verbatim-unit case below), which is never slug-filtered.
#
# Usage:
#   loop-halt.sh <issueN|prN|unit>       stop ONE driver (THIS repo's slug):
#     loop-halt.sh issue106                 -> stops pr-loop-driver-<slug>--issue106
#     loop-halt.sh pr42                     -> stops pr-loop-driver-<slug>--pr42
#     loop-halt.sh pr-loop-driver-issue106   -> stops that unit name verbatim
#   loop-halt.sh --drivers | all-drivers    stop ALL of THIS repo's driver
#                                            units (pr-loop-driver-<slug>--*,
#                                            plus legacy unslugged ones when
#                                            exactly one repo is registered)
#   loop-halt.sh --all                      stop the daemon unit AND all of
#                                            THIS repo's driver units
#   loop-halt.sh -h | --help                show this help
#
# Degrades cleanly when systemd/`systemctl --user` is unavailable (legacy-cron
# / non-systemd environments): logs a message and exits 0 — drivers spawned
# via that fallback are plain daemon children, already covered by stopping
# the daemon itself (see docs/USAGE.md's cron-less loop / failure-contract
# sections).
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=resolve-roots.sh
. "$script_dir/resolve-roots.sh"

log() { printf '%s loop-halt: %s\n' "$(date -u +%FT%TZ)" "$*" >&2; }

usage() {
  sed -n '27,38p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
}

# --- same repo_slug derivation arm-loop.sh uses for the daemon unit name ----
# (issue #227: ALSO now scopes driver unit matching below, so this repo's
# loop-halt.sh never touches a different repo's pr-loop-driver-<slug>--* units)
repo_slug() {
  basename "$root" | tr '[:upper:]' '[:lower:]' | tr -c 'a-z0-9-' '-' | sed -E 's/-+/-/g; s/^-|-$//g'
}

# --- how many repos are "registered" (armed) for this Unix user ------------
# Same reasoning/implementation as loop-daemon.sh's count_registered_repos
# (issue #227) -- duplicated here as an exact copy rather than a shared
# helper, since loop-halt.sh is a standalone ops CLI that doesn't source
# loop-daemon.sh. See loop-daemon.sh's own comment for the full rationale:
# arm-loop.sh installs exactly one PERSISTENT pr-loop-<slug>.service unit
# FILE per armed repo, so counting those unit files is the most faithful
# available equivalent of a repo registry in this codebase. The
# `grep -v '^pr-loop-driver-'` IS LOAD-BEARING, not merely defensive: a
# transient driver unit (spawned via `systemd-run --collect`) has no
# persistent unit FILE, but real systemd (observed on systemd 259) still
# lists it as a TRANSIENT entry in `list-unit-files` while active/pending GC
# (e.g. "pr-loop-driver-issue227.service transient -") -- without this
# filter, every currently-active driver would inflate the registered-repo
# count by one, corrupting the exactly-one-repo migration check
# stop_all_drivers relies on.
count_registered_repos() {
  systemctl --user list-unit-files --no-legend --plain 'pr-loop-*.service' 2>/dev/null \
    | awk '{print $1}' | grep -vc '^pr-loop-driver-'
}

# --- is $1 an old-style (pre issue #227) unslugged driver unit name? -------
# Exact copy of loop-daemon.sh's verdict_from_legacy_unit_name shape
# validation, reduced to a boolean (loop-halt.sh only needs "is this legacy",
# not the verdict text itself). The trailing all-digits check on $rest is
# what keeps a DIFFERENT repo's SLUGGED unit from being mistaken for a legacy
# one just because its slug happens to start with a colliding literal (e.g.
# slug "prod" -> "pr-loop-driver-prod-issue99" must NOT match the legacy
# "pr-loop-driver-pr<N>" shape -- "od-issue99" is not all digits).
is_legacy_driver_unit() {
  local unit="${1%.service}" rest
  case "$unit" in
    pr-loop-driver-resume-issue*)  rest="${unit#pr-loop-driver-resume-issue}" ;;
    pr-loop-driver-issue*)         rest="${unit#pr-loop-driver-issue}" ;;
    pr-loop-driver-cifix-pr*)      rest="${unit#pr-loop-driver-cifix-pr}" ;;
    pr-loop-driver-commentfix-pr*) rest="${unit#pr-loop-driver-commentfix-pr}" ;;
    pr-loop-driver-rebase-pr*)     rest="${unit#pr-loop-driver-rebase-pr}" ;;
    pr-loop-driver-pr*)            rest="${unit#pr-loop-driver-pr}" ;;
    *) return 1 ;;
  esac
  case "$rest" in
    ''|*[!0-9]*) return 1 ;;
    *) return 0 ;;
  esac
}

# --- does $1 (the remainder AFTER stripping our own
# "pr-loop-driver-<slug>--" prefix) look like one of the six valid driver
# shapes with a non-empty, all-digit <N>? (issue #232 review finding:
# prefix-overlap collision; issue #227 review, second pass: DOUBLE hyphen
# slug/shape separator) -------------------------------------------------------
# Exact-shape mirror of loop-daemon.sh's verdict_from_unit_name parsing --
# duplicated here (not sourced; loop-halt.sh is a standalone ops CLI) with a
# cross-reference comment instead, same convention as is_legacy_driver_unit
# above and count_registered_repos. Keep both in sync by hand if either ever
# changes.
#
# WHY THE SEPARATOR IS "--" (DOUBLE hyphen), NOT "-": this is the actual
# defect this fix addresses, not merely defense-in-depth. With a single
# hyphen, "pr-loop-driver-<slug>-<shape><N>", the slug/shape boundary is
# AMBIGUOUS whenever a shape keyword itself contains a hyphen ("rebase-pr",
# "cifix-pr", "commentfix-pr", "resume-issue") -- this repo's slug "a" running
# a "rebase pr=5" driver produced "pr-loop-driver-a-rebase-pr5", and a totally
# unrelated repo slugged "a-rebase" running a plain "feedback pr=5" driver
# ALSO produced "pr-loop-driver-a-rebase-pr5" -- character-for-character the
# SAME unit name for two different repos' two different verdicts. No
# remainder validation can ever disambiguate two identical strings; the
# single-hyphen separator itself was the bug. The fix: insert a second
# literal "-" right after <slug>. This is provably unambiguous because
# repo_slug() below (lowercase, every run of non-[a-z0-9-] squeezed to one
# "-", then leading/trailing "-" trimmed -- the exact copy of
# loop-daemon.sh's own $repo_slug derivation) can NEVER itself produce "--"
# and can NEVER start or end with "-". So the literal "--" immediately after
# <slug> in "pr-loop-driver-<slug>--" can ONLY be the inserted separator --
# stripping that exact prefix is therefore unambiguous: whatever remains is
# exactly the <shape><N> text, never a fragment of some other repo's slug.
# Under this fix, "a"'s own unit becomes "pr-loop-driver-a--rebase-pr5" and
# "a-rebase"'s becomes "pr-loop-driver-a-rebase--pr5" -- two different
# strings, collision gone.
#
# WHY THIS FUNCTION IS STILL LOAD-BEARING on top of the double-hyphen fix: a
# bare "starts with our own prefix" check alone does not prove the remainder
# is well-formed -- e.g. this repo's slug "a" produces our own prefix
# "pr-loop-driver-a--", and a foreign unit's remainder after that exact
# prefix could still be garbage that only partially resembles a shape (a
# shape keyword followed by non-digit text). The fix: after stripping our own
# prefix, require the remainder to be EXACTLY one of the six shape keywords
# immediately followed by a run of digits and NOTHING else. This is also what
# proves no collision is possible in general: the ONLY way a foreign repo's
# unit passes this check is if its entire text after OUR prefix is
# character-for-character one of our own driver_unit_name outputs, which
# (given the double-hyphen boundary proof above) requires the foreign slug to
# equal ours exactly -- i.e. it isn't actually a different repo at all. See
# loop-daemon.sh's verdict_from_unit_name comment for the identical argument
# spelled out in full on the daemon side of this same fix.
driver_unit_remainder_ok() {
  local rest="$1" n
  case "$rest" in
    resume-issue*)  n="${rest#resume-issue}" ;;
    issue*)         n="${rest#issue}" ;;
    cifix-pr*)      n="${rest#cifix-pr}" ;;
    commentfix-pr*) n="${rest#commentfix-pr}" ;;
    rebase-pr*)     n="${rest#rebase-pr}" ;;
    pr*)            n="${rest#pr}" ;;
    *) return 1 ;;
  esac
  case "$n" in
    ''|*[!0-9]*) return 1 ;;
    *) return 0 ;;
  esac
}

stop_unit() {
  local unit="$1"
  log "stopping $unit"
  if systemctl --user stop "$unit" 2>&1 | while IFS= read -r line; do log "  $line"; done; then
    log "stopped (or already stopped) $unit"
  else
    log "failed to stop $unit (may not exist)"
  fi
}

# --- stop every driver unit belonging to THIS repo's slug (issue #227;
# issue #232 review finding: prefix-overlap collision; issue #227 review,
# second pass: DOUBLE hyphen slug/shape separator) --------------------------
# Lists pr-loop-driver-* ACROSS THE WHOLE Unix user (same as
# loop-daemon.sh's list_active_driver_units), then per-unit: stop it if it
# carries OUR slug (via the double-hyphen "pr-loop-driver-<slug>--" prefix --
# see driver_unit_remainder_ok's comment above for why "--", not "-", is what
# actually makes this prefix unambiguous) AND the remainder after that prefix
# strictly parses as one of the six valid driver shapes
# (driver_unit_remainder_ok above -- kept as defense-in-depth for the text
# AFTER the now-unambiguous boundary); otherwise it's either a different
# repo's slugged unit (ALWAYS left alone) or a legacy unslugged unit (stopped
# only when exactly one repo is registered on this user -- same migration
# rule reattach_orphaned_drivers uses) or neither (left alone, logged).
stop_all_drivers() {
  local slug; slug="$(repo_slug)"
  local our_prefix="pr-loop-driver-$slug--"
  local units
  units="$(systemctl --user list-units --no-legend --plain --state=active,activating \
    'pr-loop-driver-*' 2>/dev/null | awk '{print $1}')"
  if [ -z "$units" ]; then
    log "no active pr-loop-driver-* units"
    return 0
  fi
  local n_repos=""
  local u rest
  while IFS= read -r u; do
    [ -n "$u" ] || continue
    case "$u" in
      "$our_prefix"*)
        rest="${u%.service}"
        rest="${rest#"$our_prefix"}"
        if driver_unit_remainder_ok "$rest"; then
          stop_unit "$u"
        else
          log "unit '$u' carries this repo's own slug prefix ($our_prefix) but its remainder does not match the <issueN|resume-issueN|prN|cifix-prN|commentfix-prN|rebase-prN> shape -- leaving it alone (its full post-prefix text is not character-for-character one of our own shapes, so it cannot actually be ours)"
        fi
        ;;
      pr-loop-driver-*)
        if is_legacy_driver_unit "$u"; then
          [ -n "$n_repos" ] || n_repos="$(count_registered_repos)"
          if [ "$n_repos" = "1" ]; then
            log "legacy unslugged unit '$u' stopped -- exactly one repo ($slug) is registered on this user"
            stop_unit "$u"
          else
            log "legacy unslugged unit '$u' left alone -- $n_repos repos are registered on this user, cannot safely attribute it to '$slug'"
          fi
        else
          log "unit '$u' does not carry this repo's slug ($slug) -- presumably a different repo's driver, leaving it running"
        fi
        ;;
    esac
  done <<< "$units"
}

if [ "$#" -lt 1 ]; then
  usage
  exit 2
fi

case "$1" in
  -h|--help)
    usage
    exit 0
    ;;
esac

if ! command -v systemctl >/dev/null 2>&1; then
  log "systemctl not found on PATH — systemd is unavailable here, nothing to stop (legacy-cron drivers are daemon children; stop/restart the daemon itself to reap them)"
  exit 0
fi

case "$1" in
  --drivers|all-drivers)
    stop_all_drivers
    ;;
  --all)
    slug="$(repo_slug)"
    stop_unit "pr-loop-$slug.service"
    stop_all_drivers
    ;;
  pr-loop-driver-*)
    stop_unit "$1"
    ;;
  issue*)
    n="${1#issue}"
    case "$n" in
      *[!0-9]*|'') log "invalid argument '$1' — expected issue<N>"; usage; exit 2 ;;
    esac
    stop_unit "pr-loop-driver-$(repo_slug)--issue$n"
    ;;
  pr*)
    n="${1#pr}"
    case "$n" in
      *[!0-9]*|'') log "invalid argument '$1' — expected pr<N>"; usage; exit 2 ;;
    esac
    stop_unit "pr-loop-driver-$(repo_slug)--pr$n"
    ;;
  *)
    log "unrecognized argument '$1' — expected issue<N>, pr<N>, a pr-loop-driver-* unit name, --drivers, or --all"
    usage
    exit 2
    ;;
esac
