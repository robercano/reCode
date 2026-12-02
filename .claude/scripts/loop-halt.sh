#!/usr/bin/env bash
# loop-halt.sh — ops helper: stop one driver / all drivers / everything
# (issue #119). Companion to loop-daemon.sh's transient-systemd-unit driver
# spawn (`pr-loop-driver-<slug>-issue<N>` / `pr-loop-driver-<slug>-pr<N>`): a
# daemon restart no longer stops an in-flight driver (that is the whole point
# of #119 — its lifetime is decoupled from the daemon's), so an operator needs
# an explicit, obvious way to stop one/all/everything instead of relying on
# `systemctl --user restart pr-loop-<repo>.service` to do it as a side effect.
#
# REPO SLUG SCOPING (issue #227): two loops (e.g. reCode and reDeploy) can run
# under ONE Unix user, each with its own daemon but sharing the SAME systemd
# --user manager. `--drivers`/`--all` below only ever stop THIS repo's own
# `pr-loop-driver-<slug>-*` units (<slug> = repo_slug(), the same derivation
# arm-loop.sh uses for the daemon unit name) — a different repo's SLUGGED
# driver is always left strictly alone. A legacy (pre-#227, unslugged) driver
# unit is adopted by the SAME one-registered-repo migration rule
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
#     loop-halt.sh issue106                 -> stops pr-loop-driver-<slug>-issue106
#     loop-halt.sh pr42                     -> stops pr-loop-driver-<slug>-pr42
#     loop-halt.sh pr-loop-driver-issue106   -> stops that unit name verbatim
#   loop-halt.sh --drivers | all-drivers    stop ALL of THIS repo's driver
#                                            units (pr-loop-driver-<slug>-*,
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
  sed -n '26,37p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
}

# --- same repo_slug derivation arm-loop.sh uses for the daemon unit name ----
# (issue #227: ALSO now scopes driver unit matching below, so this repo's
# loop-halt.sh never touches a different repo's pr-loop-driver-<slug>-* units)
repo_slug() {
  basename "$root" | tr '[:upper:]' '[:lower:]' | tr -c 'a-z0-9-' '-' | sed -E 's/-+/-/g; s/^-|-$//g'
}

# --- how many repos are "registered" (armed) for this Unix user ------------
# Same reasoning/implementation as loop-daemon.sh's count_registered_repos
# (issue #227) -- duplicated here as an exact copy rather than a shared
# helper, since loop-halt.sh is a standalone ops CLI that doesn't source
# loop-daemon.sh. See loop-daemon.sh's own comment for the full rationale:
# arm-loop.sh installs exactly one PERSISTENT pr-loop-<slug>.service unit
# FILE per armed repo (a transient pr-loop-driver-* unit, spawned with
# --collect, never shows up in list-unit-files), so counting those unit files
# is the most faithful available equivalent of a repo registry in this
# codebase.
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

stop_unit() {
  local unit="$1"
  log "stopping $unit"
  if systemctl --user stop "$unit" 2>&1 | while IFS= read -r line; do log "  $line"; done; then
    log "stopped (or already stopped) $unit"
  else
    log "failed to stop $unit (may not exist)"
  fi
}

# --- stop every driver unit belonging to THIS repo's slug (issue #227) -----
# Lists pr-loop-driver-* ACROSS THE WHOLE Unix user (same as
# loop-daemon.sh's list_active_driver_units), then per-unit: stop it if it
# carries OUR slug; otherwise it's either a different repo's slugged unit
# (ALWAYS left alone) or a legacy unslugged unit (stopped only when exactly
# one repo is registered on this user -- same migration rule
# reattach_orphaned_drivers uses) or neither (left alone, logged).
stop_all_drivers() {
  local slug; slug="$(repo_slug)"
  local our_prefix="pr-loop-driver-$slug-"
  local units
  units="$(systemctl --user list-units --no-legend --plain --state=active,activating \
    'pr-loop-driver-*' 2>/dev/null | awk '{print $1}')"
  if [ -z "$units" ]; then
    log "no active pr-loop-driver-* units"
    return 0
  fi
  local n_repos=""
  local u
  while IFS= read -r u; do
    [ -n "$u" ] || continue
    case "$u" in
      "$our_prefix"*)
        stop_unit "$u"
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
    stop_unit "pr-loop-driver-$(repo_slug)-issue$n"
    ;;
  pr*)
    n="${1#pr}"
    case "$n" in
      *[!0-9]*|'') log "invalid argument '$1' — expected pr<N>"; usage; exit 2 ;;
    esac
    stop_unit "pr-loop-driver-$(repo_slug)-pr$n"
    ;;
  *)
    log "unrecognized argument '$1' — expected issue<N>, pr<N>, a pr-loop-driver-* unit name, --drivers, or --all"
    usage
    exit 2
    ;;
esac
