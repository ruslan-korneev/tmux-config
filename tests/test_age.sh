#!/usr/bin/env bash
# tests/test_age.sh — pins scripts/crash-age.sh, the status segment that shows the last save age:
# "saved N min ago" (floor of whole minutes since @crash-saved-at, epoch seconds), warning style
# #[fg=red,bold] when N > 10, "not saved" in warning style when the option is unset / not a number /
# the server is unreachable, and exit 0 in every case.
# Not covered: where the segment is placed in the status bar, who writes @crash-saved-at.
#
# Usage: bash tests/test_age.sh
# Exit codes: 0 all assertions passed; 1 any failed; 2 missing prerequisite.

set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=tests/lib.sh
source "$HERE/lib.sh"

AGE_SCRIPT="$CRT_WORKTREE/scripts/crash-age.sh"
WARN='#[fg=red,bold]'

assert_not_contains() {
  if [[ "$3" != *"$2"* ]]; then
    crt_ok "$1"
  else
    crt_not_ok "$1"
    printf '     expected NOT to contain: %s\n     actual: %s\n' "$2" "$3"
  fi
}

crt_setup
crt_start

# The script talks to "its" server through $TMUX, as it does when run by #() in status-right.
socket="$(crt_tmux display -p '#{socket_path}')"
server_pid="$(crt_tmux display -p '#{pid}')"
AGE_OUT=""
AGE_RC=0
# run_age [TMUX-value] — run crash-age.sh; sets AGE_OUT and AGE_RC.
run_age() {
  local tmux_env="${1:-$socket,$server_pid,0}"
  AGE_RC=0
  AGE_OUT="$(env TMUX="$tmux_env" bash "$AGE_SCRIPT" 2>/dev/null)" || AGE_RC=$?
}
set_saved_at() { crt_tmux set -g @crash-saved-at "$1"; }

# --- fresh save ------------------------------------------------------------------------------
set_saved_at "$(date +%s)"
run_age
assert_eq "saved now: exits 0" "0" "$AGE_RC"
assert_contains "saved now: prints 'saved 0 min ago'" "saved 0 min ago" "$AGE_OUT"
assert_not_contains "saved now: no warning style" "$WARN" "$AGE_OUT"

# --- 3 minutes -------------------------------------------------------------------------------
set_saved_at "$(($(date +%s) - 180))"
run_age
assert_eq "saved 180 s ago: exits 0" "0" "$AGE_RC"
assert_contains "saved 180 s ago: prints 'saved 3 min ago'" "saved 3 min ago" "$AGE_OUT"
assert_not_contains "saved 180 s ago: no warning style" "$WARN" "$AGE_OUT"

# --- floor, not round (derived): 239 s is still 3 min -----------------------------------------
set_saved_at "$(($(date +%s) - 239))"
run_age
assert_contains "saved 239 s ago: floors to 'saved 3 min ago'" "saved 3 min ago" "$AGE_OUT"

# --- boundary (derived): exactly 10 min is not > 10 -------------------------------------------
set_saved_at "$(($(date +%s) - 600))"
run_age
assert_contains "saved 600 s ago: prints 'saved 10 min ago'" "saved 10 min ago" "$AGE_OUT"
assert_not_contains "saved 600 s ago: no warning style (N > 10 only)" "$WARN" "$AGE_OUT"

# --- 11 minutes: warning ---------------------------------------------------------------------
set_saved_at "$(($(date +%s) - 660))"
run_age
assert_eq "saved 660 s ago: exits 0" "0" "$AGE_RC"
assert_contains "saved 660 s ago: warning style" "$WARN" "$AGE_OUT"
assert_contains "saved 660 s ago: prints 'saved 11 min ago'" "saved 11 min ago" "$AGE_OUT"

# --- unset -----------------------------------------------------------------------------------
crt_tmux set -gu @crash-saved-at
run_age
assert_eq "unset: exits 0" "0" "$AGE_RC"
assert_contains "unset: prints 'not saved'" "not saved" "$AGE_OUT"
assert_contains "unset: warning style" "$WARN" "$AGE_OUT"
assert_not_contains "unset: no 'min ago'" "min ago" "$AGE_OUT"

# --- not a number ----------------------------------------------------------------------------
set_saved_at "abc"
run_age
assert_eq "'abc': exits 0" "0" "$AGE_RC"
assert_contains "'abc': prints 'not saved'" "not saved" "$AGE_OUT"
assert_contains "'abc': warning style" "$WARN" "$AGE_OUT"

# --- empty string (derived failure path: not a number) ---------------------------------------
set_saved_at ""
run_age
assert_eq "empty: exits 0" "0" "$AGE_RC"
assert_contains "empty: prints 'not saved'" "not saved" "$AGE_OUT"
assert_contains "empty: warning style" "$WARN" "$AGE_OUT"

# --- server unreachable (derived: "always exits 0", option cannot be read = unset) ------------
run_age "$CRT_TMP/no-such-socket,1,0"
assert_eq "no server: exits 0" "0" "$AGE_RC"
assert_contains "no server: prints 'not saved'" "not saved" "$AGE_OUT"

# --- read-only: the script does not change the option -----------------------------------------
saved="$(($(date +%s) - 60))"
set_saved_at "$saved"
run_age
assert_eq "read-only: @crash-saved-at unchanged" "$saved" "$(crt_tmux show -gqv @crash-saved-at)"

crt_finish
