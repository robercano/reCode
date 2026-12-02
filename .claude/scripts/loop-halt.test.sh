#!/usr/bin/env bash
# loop-halt.test.sh — offline smoke test for loop-halt.sh (issue #119).
#
# Builds a throwaway fixture `.claude/scripts/` (mirroring loop-daemon.test.sh's
# own convention) containing the REAL loop-halt.sh + resolve-roots.sh, with a
# fake `systemctl` stub prepended onto PATH that records every invocation
# instead of touching the real (or, in this sandbox, non-functional) user
# systemd bus. Exit 0 on success, non-zero if any assertion fails. Runnable
# bare: bash .claude/scripts/loop-halt.test.sh
set -uo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
loop_halt_src="$script_dir/loop-halt.sh"
resolve_roots_src="$script_dir/resolve-roots.sh"

work="$(mktemp -d "${TMPDIR:-/tmp}/loop-halt-test.XXXXXX")"
trap 'rm -rf "$work"' EXIT

# --- curated PATH (post-review finding #4) -----------------------------------
# Scenario 2 needs systemctl to be genuinely ABSENT so it deterministically
# hits the "systemd unavailable" degrade branch — a plain `PATH=/usr/bin:/bin`
# still resolves the real host's own systemctl on essentially every Linux/CI
# host, including this sandbox, which made scenario 2's assertion a no-op
# everywhere it actually needed to run. Build a curated bin/ that symlinks in
# ONLY the standard utilities loop-halt.sh + resolve-roots.sh actually need
# from the real /usr/bin:/bin, deliberately EXCLUDING systemctl/systemd-run —
# mirrors loop-daemon.test.sh's own curated_bin technique exactly.
curated_bin="$work/curated-bin"
mkdir -p "$curated_bin"
for tool in bash sh cat sed awk grep head tail tr wc mkdir mktemp rm date printf \
  kill git sleep basename dirname cut sort uniq env true false; do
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

new_fixture() {
  # $1=name -> prints fixture root, containing the real loop-halt.sh +
  # resolve-roots.sh under .claude/scripts/ (so resolve-roots.sh's own
  # */.claude/scripts detection makes $root == the fixture root).
  local name="$1"
  local dir="$work/$name"
  mkdir -p "$dir/.claude/scripts" "$dir/bin"
  cp "$loop_halt_src" "$dir/.claude/scripts/loop-halt.sh"
  cp "$resolve_roots_src" "$dir/.claude/scripts/resolve-roots.sh"
  chmod +x "$dir/.claude/scripts"/*.sh
  printf '%s\n' "$dir"
}

fake_systemctl() {
  # $1=fixture root $2=script body (the case/dispatch logic ONLY — the
  # boilerplate arg-logging header is added here) -> installs bin/systemctl.
  local dir="$1" body="$2"
  {
    printf '#!/usr/bin/env bash\n'
    printf 'echo "systemctl-args:$*" >> "%s/systemctl.calls"\n' "$dir"
    printf '%s\n' "$body"
  } > "$dir/bin/systemctl"
  chmod +x "$dir/bin/systemctl"
}

run_halt() {
  # $1=fixture root; remaining args passed straight to loop-halt.sh.
  local dir="$1"; shift
  ( cd "$dir" && PATH="$dir/bin:/usr/bin:/bin" bash .claude/scripts/loop-halt.sh "$@" )
}

# ---------------------------------------------------------------------------
# 1. -h / --help: usage text, exit 0, no systemctl call at all.
# ---------------------------------------------------------------------------
dir1="$(new_fixture scenario1)"
fake_systemctl "$dir1" 'exit 0'
out1="$(run_halt "$dir1" -h 2>&1)"
rc1=$?
check "scenario 1 (-h): exit 0" [ "$rc1" -eq 0 ]
check "scenario 1: usage text mentions --drivers" bash -c 'printf "%s" "$1" | grep -q -- "--drivers"' _ "$out1"
check "scenario 1: no systemctl call was made for -h" [ ! -f "$dir1/systemctl.calls" ]

# ---------------------------------------------------------------------------
# 2. No systemctl on PATH at all: degrades cleanly, exit 0, explanatory log.
# Uses $curated_bin (not a bare /usr/bin:/bin) so this DETERMINISTICALLY hits
# the no-systemctl branch regardless of host — essentially every Linux/CI
# host (including this sandbox) has a real systemctl on /usr/bin:/bin, which
# previously made this assertion a silent no-op everywhere it mattered.
# ---------------------------------------------------------------------------
dir2="$(new_fixture scenario2)"
out2="$( ( cd "$dir2" && PATH="$curated_bin" bash .claude/scripts/loop-halt.sh issue1 2>&1 ) )"
rc2=$?
check "scenario 2 (no systemctl anywhere): exit 0" [ "$rc2" -eq 0 ]
check "scenario 2: explains systemd is unavailable" bash -c 'printf "%s" "$1" | grep -qi "systemctl not found"' _ "$out2"

# ---------------------------------------------------------------------------
# 3. loop-halt.sh issue106 -> stops pr-loop-driver-<slug>-issue106 (issue #227:
#    the single-unit shorthand is always scoped to THIS repo's own slug,
#    "scenario3" here since that's this fixture's basename).
# ---------------------------------------------------------------------------
dir3="$(new_fixture scenario3)"
fake_systemctl "$dir3" '
case "$*" in
  "--user stop pr-loop-driver-scenario3-issue106") exit 0 ;;
  *) exit 0 ;;
esac'
run_halt "$dir3" issue106 >/dev/null 2>&1
check "scenario 3 (issue106): stopped exactly pr-loop-driver-scenario3-issue106" bash -c '
  grep -qF "stop pr-loop-driver-scenario3-issue106" "$1"' _ "$dir3/systemctl.calls"

# ---------------------------------------------------------------------------
# 4. loop-halt.sh pr42 -> stops pr-loop-driver-<slug>-pr42 (issue #227).
# ---------------------------------------------------------------------------
dir4="$(new_fixture scenario4)"
fake_systemctl "$dir4" 'exit 0'
run_halt "$dir4" pr42 >/dev/null 2>&1
check "scenario 4 (pr42): stopped exactly pr-loop-driver-scenario4-pr42" bash -c '
  grep -qF "stop pr-loop-driver-scenario4-pr42" "$1"' _ "$dir4/systemctl.calls"

# ---------------------------------------------------------------------------
# 5. loop-halt.sh <verbatim unit name>: passed straight through unchanged,
#    NEVER slug-filtered -- an operator naming an exact unit (another repo's,
#    or a legacy unslugged one) is never second-guessed.
# ---------------------------------------------------------------------------
dir5="$(new_fixture scenario5)"
fake_systemctl "$dir5" 'exit 0'
run_halt "$dir5" pr-loop-driver-issue999 >/dev/null 2>&1
check "scenario 5 (verbatim unit): stopped exactly the given unit name" bash -c '
  grep -qF "stop pr-loop-driver-issue999" "$1"' _ "$dir5/systemctl.calls"

# ---------------------------------------------------------------------------
# 6. loop-halt.sh --drivers: lists active pr-loop-driver-* units carrying
#    THIS repo's own slug ("scenario6"), stops each.
# ---------------------------------------------------------------------------
dir6="$(new_fixture scenario6)"
fake_systemctl "$dir6" '
case "$*" in
  *list-units*)
    echo "pr-loop-driver-scenario6-issue7.service loaded active running one"
    echo "pr-loop-driver-scenario6-pr9.service loaded active running two"
    exit 0
    ;;
  *) exit 0 ;;
esac'
run_halt "$dir6" --drivers >/dev/null 2>&1
check "scenario 6 (--drivers): stopped pr-loop-driver-scenario6-issue7" bash -c '
  grep -qF "stop pr-loop-driver-scenario6-issue7" "$1"' _ "$dir6/systemctl.calls"
check "scenario 6 (--drivers): stopped pr-loop-driver-scenario6-pr9" bash -c '
  grep -qF "stop pr-loop-driver-scenario6-pr9" "$1"' _ "$dir6/systemctl.calls"

# ---------------------------------------------------------------------------
# 7. loop-halt.sh --all: stops the daemon unit (repo-slug derived) AND every
#    active driver unit carrying that SAME slug.
# ---------------------------------------------------------------------------
dir7="$(new_fixture My-Repo_Fixture7)"
fake_systemctl "$dir7" '
case "$*" in
  *list-units*)
    echo "pr-loop-driver-my-repo-fixture7-issue3.service loaded active running one"
    exit 0
    ;;
  *) exit 0 ;;
esac'
run_halt "$dir7" --all >/dev/null 2>&1
check "scenario 7 (--all): stopped the repo-slug daemon unit" bash -c '
  grep -qF "stop pr-loop-my-repo-fixture7.service" "$1"' _ "$dir7/systemctl.calls"
check "scenario 7 (--all): also stopped the active driver unit" bash -c '
  grep -qF "stop pr-loop-driver-my-repo-fixture7-issue3" "$1"' _ "$dir7/systemctl.calls"

# ---------------------------------------------------------------------------
# 8. loop-halt.sh --drivers with NO active units: no stop call at all.
# ---------------------------------------------------------------------------
dir8="$(new_fixture scenario8)"
fake_systemctl "$dir8" '
case "$*" in
  *list-units*) exit 0 ;;
  *) exit 0 ;;
esac'
out8="$(run_halt "$dir8" --drivers 2>&1)"
check "scenario 8 (--drivers, none active): logs nothing-to-stop" bash -c 'printf "%s" "$1" | grep -qi "no active pr-loop-driver"' _ "$out8"
check "scenario 8: no stop call was ever made" bash -c '! grep -q " stop " "$1" 2>/dev/null' _ "$dir8/systemctl.calls"

# ---------------------------------------------------------------------------
# 9. Argument validation: no args / unknown / malformed issue|pr -> usage, exit 2.
# ---------------------------------------------------------------------------
dir9="$(new_fixture scenario9)"
fake_systemctl "$dir9" 'exit 0'
run_halt "$dir9" >/dev/null 2>&1
check "scenario 9 (no args): exit 2" [ "$?" -eq 2 ]
run_halt "$dir9" bogus >/dev/null 2>&1
check "scenario 9 (unknown arg): exit 2" [ "$?" -eq 2 ]
run_halt "$dir9" issueX >/dev/null 2>&1
check "scenario 9 (malformed issueX): exit 2" [ "$?" -eq 2 ]
run_halt "$dir9" prX >/dev/null 2>&1
check "scenario 9 (malformed prX): exit 2" [ "$?" -eq 2 ]

# ---------------------------------------------------------------------------
# 10. loop-halt.sh --drivers NEVER stops a different repo's SLUGGED unit
#     (issue #227): active units include one carrying a foreign slug
#     ("otherrepo") alongside one carrying THIS fixture's own ("scenario10").
#     Assert: ours is stopped, the foreign one is left running.
# ---------------------------------------------------------------------------
dir10="$(new_fixture scenario10)"
fake_systemctl "$dir10" '
case "$*" in
  *list-units*)
    echo "pr-loop-driver-scenario10-issue11.service loaded active running ours"
    echo "pr-loop-driver-otherrepo-issue22.service loaded active running foreign"
    exit 0
    ;;
  *) exit 0 ;;
esac'
run_halt "$dir10" --drivers >/dev/null 2>&1
check "scenario 10 (--drivers): stopped our own slugged unit" bash -c '
  grep -qF "stop pr-loop-driver-scenario10-issue11" "$1"' _ "$dir10/systemctl.calls"
check "scenario 10 (--drivers): NEVER stopped the foreign repo's slugged unit" bash -c '
  ! grep -qF "stop pr-loop-driver-otherrepo-issue22" "$1"' _ "$dir10/systemctl.calls"

# ---------------------------------------------------------------------------
# 11. loop-halt.sh --drivers ADOPTS a legacy unslugged unit when exactly ONE
#     repo is registered on this user (issue #227 migration rule) -- same
#     rule loop-daemon.sh's reattach_orphaned_drivers uses.
# ---------------------------------------------------------------------------
dir11="$(new_fixture scenario11)"
fake_systemctl "$dir11" '
case "$*" in
  *list-units*)
    echo "pr-loop-driver-issue77.service loaded active running legacy unslugged"
    exit 0
    ;;
  *list-unit-files*)
    echo "pr-loop-scenario11.service enabled"
    exit 0
    ;;
  *) exit 0 ;;
esac'
out11="$(run_halt "$dir11" --drivers 2>&1)"
check "scenario 11 (legacy, one repo registered): stopped the legacy unslugged unit" bash -c '
  grep -qF "stop pr-loop-driver-issue77" "$1"' _ "$dir11/systemctl.calls"
check "scenario 11: log says the legacy unit was stopped because exactly one repo is registered" bash -c '
  printf "%s" "$1" | grep -qi "exactly one repo"' _ "$out11"

# ---------------------------------------------------------------------------
# 12. loop-halt.sh --drivers LEAVES a legacy unslugged unit ALONE when
#     MULTIPLE repos are registered on this user (issue #227 migration rule)
#     -- cannot safely guess which repo it belongs to.
# ---------------------------------------------------------------------------
dir12="$(new_fixture scenario12)"
fake_systemctl "$dir12" '
case "$*" in
  *list-units*)
    echo "pr-loop-driver-issue88.service loaded active running legacy unslugged"
    exit 0
    ;;
  *list-unit-files*)
    printf "pr-loop-scenario12.service enabled\npr-loop-otherrepo.service enabled\n"
    exit 0
    ;;
  *) exit 0 ;;
esac'
out12="$(run_halt "$dir12" --drivers 2>&1)"
check "scenario 12 (legacy, two repos registered): the legacy unit was NEVER stopped" bash -c '
  ! grep -qF "stop pr-loop-driver-issue88" "$1"' _ "$dir12/systemctl.calls"
check "scenario 12: log says the legacy unit was left alone, citing 2 registered repos" bash -c '
  printf "%s" "$1" | grep -qi "left alone" && printf "%s" "$1" | grep -q "2 repos"' _ "$out12"

# ---------------------------------------------------------------------------
# 13. Hyphenated slug: --drivers matches/stops a unit whose slug ITSELF
#     contains a hyphen (issue #227) by the known literal prefix, not by
#     naive hyphen-splitting -- and still correctly ignores a DIFFERENT
#     hyphenated slug.
# ---------------------------------------------------------------------------
dir13="$(new_fixture my-cool-repo13)"
fake_systemctl "$dir13" '
case "$*" in
  *list-units*)
    echo "pr-loop-driver-my-cool-repo13-issue55.service loaded active running ours"
    echo "pr-loop-driver-my-other-repo-issue66.service loaded active running foreign"
    exit 0
    ;;
  *) exit 0 ;;
esac'
run_halt "$dir13" --drivers >/dev/null 2>&1
check "scenario 13 (hyphenated slug): stopped our own hyphenated-slug unit" bash -c '
  grep -qF "stop pr-loop-driver-my-cool-repo13-issue55" "$1"' _ "$dir13/systemctl.calls"
check "scenario 13: NEVER stopped the different hyphenated-slug unit" bash -c '
  ! grep -qF "stop pr-loop-driver-my-other-repo-issue66" "$1"' _ "$dir13/systemctl.calls"

echo ""
if [ "$fail" -eq 0 ]; then
  echo "loop-halt.test.sh: PASS ($ok checks)"
  exit 0
else
  echo "loop-halt.test.sh: FAIL (see FAIL lines above)"
  exit 1
fi
