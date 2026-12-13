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
  "--user stop pr-loop-driver-scenario3--issue106") exit 0 ;;
  *) exit 0 ;;
esac'
run_halt "$dir3" issue106 >/dev/null 2>&1
check "scenario 3 (issue106): stopped exactly pr-loop-driver-scenario3--issue106" bash -c '
  grep -qF "stop pr-loop-driver-scenario3--issue106" "$1"' _ "$dir3/systemctl.calls"

# ---------------------------------------------------------------------------
# 4. loop-halt.sh pr42 -> stops pr-loop-driver-<slug>-pr42 (issue #227).
# ---------------------------------------------------------------------------
dir4="$(new_fixture scenario4)"
fake_systemctl "$dir4" 'exit 0'
run_halt "$dir4" pr42 >/dev/null 2>&1
check "scenario 4 (pr42): stopped exactly pr-loop-driver-scenario4--pr42" bash -c '
  grep -qF "stop pr-loop-driver-scenario4--pr42" "$1"' _ "$dir4/systemctl.calls"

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
    echo "pr-loop-driver-scenario6--issue7.service loaded active running one"
    echo "pr-loop-driver-scenario6--pr9.service loaded active running two"
    exit 0
    ;;
  *) exit 0 ;;
esac'
run_halt "$dir6" --drivers >/dev/null 2>&1
check "scenario 6 (--drivers): stopped pr-loop-driver-scenario6--issue7" bash -c '
  grep -qF "stop pr-loop-driver-scenario6--issue7" "$1"' _ "$dir6/systemctl.calls"
check "scenario 6 (--drivers): stopped pr-loop-driver-scenario6--pr9" bash -c '
  grep -qF "stop pr-loop-driver-scenario6--pr9" "$1"' _ "$dir6/systemctl.calls"

# ---------------------------------------------------------------------------
# 7. loop-halt.sh --all: stops the daemon unit (repo-slug derived) AND every
#    active driver unit carrying that SAME slug.
# ---------------------------------------------------------------------------
dir7="$(new_fixture My-Repo_Fixture7)"
fake_systemctl "$dir7" '
case "$*" in
  *list-units*)
    echo "pr-loop-driver-my-repo-fixture7--issue3.service loaded active running one"
    exit 0
    ;;
  *) exit 0 ;;
esac'
run_halt "$dir7" --all >/dev/null 2>&1
check "scenario 7 (--all): stopped the repo-slug daemon unit" bash -c '
  grep -qF "stop pr-loop-my-repo-fixture7.service" "$1"' _ "$dir7/systemctl.calls"
check "scenario 7 (--all): also stopped the active driver unit" bash -c '
  grep -qF "stop pr-loop-driver-my-repo-fixture7--issue3" "$1"' _ "$dir7/systemctl.calls"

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
    echo "pr-loop-driver-scenario10--issue11.service loaded active running ours"
    echo "pr-loop-driver-otherrepo-issue22.service loaded active running foreign"
    exit 0
    ;;
  *) exit 0 ;;
esac'
run_halt "$dir10" --drivers >/dev/null 2>&1
check "scenario 10 (--drivers): stopped our own slugged unit" bash -c '
  grep -qF "stop pr-loop-driver-scenario10--issue11" "$1"' _ "$dir10/systemctl.calls"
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
    echo "pr-loop-driver-my-cool-repo13--issue55.service loaded active running ours"
    echo "pr-loop-driver-my-other-repo--issue66.service loaded active running foreign"
    exit 0
    ;;
  *) exit 0 ;;
esac'
run_halt "$dir13" --drivers >/dev/null 2>&1
check "scenario 13 (hyphenated slug): stopped our own hyphenated-slug unit" bash -c '
  grep -qF "stop pr-loop-driver-my-cool-repo13--issue55" "$1"' _ "$dir13/systemctl.calls"
check "scenario 13: NEVER stopped the different hyphenated-slug unit" bash -c '
  ! grep -qF "stop pr-loop-driver-my-other-repo--issue66" "$1"' _ "$dir13/systemctl.calls"

# ---------------------------------------------------------------------------
# 14. Prefix-overlap collision, defense-in-depth (issue #232 review finding;
#     issue #227 review, second pass: DOUBLE hyphen slug/shape separator):
#     --drivers as repo slug "a" (prefix "pr-loop-driver-a--") must stop its
#     own well-formed "pr-loop-driver-a--issue5", leave a unit carrying that
#     SAME exact prefix but a non-shape remainder ("pr-loop-driver-a--bogus5")
#     strictly alone (driver_unit_remainder_ok's own defense-in-depth), AND
#     leave an UNRELATED repo slugged "a-b"'s unit
#     ("pr-loop-driver-a-b--issue5") alone too -- but for a DIFFERENT reason
#     now: the double-hyphen separator means "a-b"'s unit doesn't even carry
#     our own "pr-loop-driver-a--" prefix at all (no remainder validation
#     needed to reject it), so the log explains it via the "different repo"
#     path, not the "does not match" path.
# ---------------------------------------------------------------------------
dir14="$(new_fixture a)"
fake_systemctl "$dir14" '
case "$*" in
  *list-units*)
    echo "pr-loop-driver-a--issue5.service loaded active running ours"
    echo "pr-loop-driver-a--bogus5.service loaded active running ours, but a garbage shape"
    echo "pr-loop-driver-a-b--issue5.service loaded active running unrelated repo a-b"
    exit 0
    ;;
  *) exit 0 ;;
esac'
out14="$(run_halt "$dir14" --drivers 2>&1)"
check "scenario 14 (prefix-overlap): stopped our own pr-loop-driver-a--issue5" bash -c '
  grep -qF "stop pr-loop-driver-a--issue5" "$1"' _ "$dir14/systemctl.calls"
check "scenario 14: NEVER stopped the same-prefix garbage-shape unit pr-loop-driver-a--bogus5" bash -c '
  ! grep -qF "stop pr-loop-driver-a--bogus5" "$1"' _ "$dir14/systemctl.calls"
check "scenario 14: log explains the garbage-shape unit (same prefix) was left alone via the shape-mismatch path" bash -c '
  printf "%s" "$1" | grep -qi "does not match"' _ "$out14"
check "scenario 14: NEVER stopped the unrelated repo'\''s pr-loop-driver-a-b--issue5 (does not even carry our prefix)" bash -c '
  ! grep -qF "stop pr-loop-driver-a-b--issue5" "$1"' _ "$dir14/systemctl.calls"
check "scenario 14: log explains the unrelated repo'\''s unit was left alone via the different-repo path (no shared prefix at all)" bash -c '
  printf "%s" "$1" | grep -qi "presumably a different repo"' _ "$out14"

# ---------------------------------------------------------------------------
# 15. count_registered_repos excludes a TRANSIENT pr-loop-driver-* unit even
#     when real systemd ALSO lists it in list-unit-files (issue #232 review
#     finding: observed on systemd 259, a transient --collect unit shows up
#     there as e.g. "pr-loop-driver-issue99.service transient -" while
#     active/pending GC -- the grep -v '^pr-loop-driver-' filter is
#     load-bearing, not merely defensive). Same shape as scenario 11 (legacy
#     unit adopted when exactly one repo is registered), but list-unit-files
#     here ALSO reports a transient driver line alongside the one real
#     persistent daemon unit -- the count must still read as 1, not 2, or
#     the legacy unit would be wrongly left alone.
# ---------------------------------------------------------------------------
dir15="$(new_fixture scenario15)"
fake_systemctl "$dir15" '
case "$*" in
  *list-units*)
    echo "pr-loop-driver-issue99.service loaded active running legacy unslugged"
    exit 0
    ;;
  *list-unit-files*)
    printf "pr-loop-scenario15.service enabled\npr-loop-driver-issue99.service transient -\n"
    exit 0
    ;;
  *) exit 0 ;;
esac'
out15="$(run_halt "$dir15" --drivers 2>&1)"
check "scenario 15 (transient unit in list-unit-files): the legacy unit was still stopped (count_registered_repos correctly reads 1, not 2)" bash -c '
  grep -qF "stop pr-loop-driver-issue99" "$1"' _ "$dir15/systemctl.calls"
check "scenario 15: log says the legacy unit was stopped because exactly one repo is registered" bash -c '
  printf "%s" "$1" | grep -qi "exactly one repo"' _ "$out15"

# ---------------------------------------------------------------------------
# 16. The REAL collision defect a single hyphen could not avoid (issue #227
#     review, second pass), now fixed by the double hyphen: --drivers as repo
#     slug "a" (prefix "pr-loop-driver-a--") must leave THREE unrelated
#     repos' units strictly alone -- "a-rebase" running "feedback pr=5"
#     ("pr-loop-driver-a-rebase--pr5"), "a-resume" running
#     "advance issue=5" ("pr-loop-driver-a-resume--issue5"), and "a-cifix"
#     running "feedback pr=7" ("pr-loop-driver-a-cifix--pr7") -- while still
#     stopping its OWN "rebase pr=5" unit, which under the double-hyphen fix
#     is a DIFFERENT string ("pr-loop-driver-a--rebase-pr5") from the foreign
#     "a-rebase" repo's unit above. Under the OLD single-hyphen scheme, our
#     own "rebase pr=5" unit ("pr-loop-driver-a-rebase-pr5") was
#     byte-IDENTICAL to the foreign "a-rebase" repo's "feedback pr=5" unit --
#     this scenario proves that string collision no longer exists at all.
# ---------------------------------------------------------------------------
dir16="$(new_fixture a)"
fake_systemctl "$dir16" '
case "$*" in
  *list-units*)
    echo "pr-loop-driver-a-rebase--pr5.service loaded active running foreign repo a-rebase feedback pr5"
    echo "pr-loop-driver-a-resume--issue5.service loaded active running foreign repo a-resume advance issue5"
    echo "pr-loop-driver-a-cifix--pr7.service loaded active running foreign repo a-cifix feedback pr7"
    echo "pr-loop-driver-a--rebase-pr5.service loaded active running our own rebase pr5"
    exit 0
    ;;
  *) exit 0 ;;
esac'
run_halt "$dir16" --drivers >/dev/null 2>&1
check "scenario 16 (double-hyphen collision guard): stopped our own pr-loop-driver-a--rebase-pr5" bash -c '
  grep -qF "stop pr-loop-driver-a--rebase-pr5" "$1"' _ "$dir16/systemctl.calls"
check "scenario 16: NEVER stopped foreign repo a-rebase'\''s pr-loop-driver-a-rebase--pr5 (feedback pr=5, not our rebase pr=5)" bash -c '
  ! grep -qF "stop pr-loop-driver-a-rebase--pr5" "$1"' _ "$dir16/systemctl.calls"
check "scenario 16: NEVER stopped foreign repo a-resume'\''s pr-loop-driver-a-resume--issue5" bash -c '
  ! grep -qF "stop pr-loop-driver-a-resume--issue5" "$1"' _ "$dir16/systemctl.calls"
check "scenario 16: NEVER stopped foreign repo a-cifix'\''s pr-loop-driver-a-cifix--pr7" bash -c '
  ! grep -qF "stop pr-loop-driver-a-cifix--pr7" "$1"' _ "$dir16/systemctl.calls"

# ---------------------------------------------------------------------------
# 17. The formerly-colliding slug round-trips correctly for its OWN repo
#     (issue #227 review, second pass): a fixture whose basename IS
#     "a-rebase" (the exact slug that collided with repo "a"'s rebase shape
#     under the old single-hyphen scheme) must still stop its OWN plain
#     "feedback pr=5" driver ("pr-loop-driver-a-rebase--pr5") via both the
#     single-unit shorthand and --drivers -- being a slug that happens to
#     extend another repo's slug is not itself a problem, only colliding
#     with it was.
# ---------------------------------------------------------------------------
dir17="$(new_fixture a-rebase)"
fake_systemctl "$dir17" 'exit 0'
run_halt "$dir17" pr5 >/dev/null 2>&1
check "scenario 17 (a-rebase round-trip, shorthand): stopped exactly pr-loop-driver-a-rebase--pr5" bash -c '
  grep -qF "stop pr-loop-driver-a-rebase--pr5" "$1"' _ "$dir17/systemctl.calls"

dir17b="$(new_fixture a-rebase2)"
fake_systemctl "$dir17b" '
case "$*" in
  *list-units*)
    echo "pr-loop-driver-a-rebase2--pr5.service loaded active running its own feedback pr5"
    exit 0
    ;;
  *) exit 0 ;;
esac'
run_halt "$dir17b" --drivers >/dev/null 2>&1
check "scenario 17b (a-rebase round-trip, --drivers): stopped exactly pr-loop-driver-a-rebase2--pr5" bash -c '
  grep -qF "stop pr-loop-driver-a-rebase2--pr5" "$1"' _ "$dir17b/systemctl.calls"

echo ""
if [ "$fail" -eq 0 ]; then
  echo "loop-halt.test.sh: PASS ($ok checks)"
  exit 0
else
  echo "loop-halt.test.sh: FAIL (see FAIL lines above)"
  exit 1
fi
