#!/usr/bin/env bash
# tests/test_autosave.sh — pins T2: scripts/crash-autosave.sh (per-server single-instance loop that
# runs crash-save.sh every @crash-autosave-interval seconds and exits when its server is gone; on its
# first run per server it pins @crash-restore-candidate to last's target, reads and deletes
# <resurrect-dir>/clean-exit and sets @crash-last-exit=clean|unplanned) and scripts/crash-exit-mark.sh
# (session-closed hook: writes <resurrect-dir>/clean-exit only when no session remains).
# The loop is started here with `run-shell -b` and the hooks are set here; config wiring is T7.
# Not covered: the 0-sessions skip (a server with exit-empty on dies with its last session),
# the stale save lock (tests/test_save.sh), restore.
#
# Usage: bash tests/test_autosave.sh
# Exit codes: 0 all assertions passed; 1 any failed; 2 missing prerequisite.

set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=tests/lib.sh
source "$HERE/lib.sh"

crt_setup

S="$CRT_ROOT/scripts"
INTERVAL=2
FAKE="tmux_resurrect_20000101T000000.txt" # last's target when the server boots

snap_count() {
  find "$CRT_RESURRECT_DIR" -maxdepth 1 -name 'tmux_resurrect_*.txt' | wc -l | tr -d ' '
}

last_target() {
  if [[ -L "$CRT_RESURRECT_DIR/last" ]]; then readlink "$CRT_RESURRECT_DIR/last"; fi
}

opt() {
  crt_tmux show -gqv "$1" 2>/dev/null || true
}

# wait_next_save DESC — block until @crash-saved-at differs from its value now, i.e. one more
# post-save-all hook ran. Resurrect writes a snapshot, then relinks last or removes the file, then runs
# the hook, so right after the stamp moves no save is mid-flight (the next one is an interval away):
# the only safe moment to sample the resurrect dir.
wait_next_save() {
  local stamp
  # shellcheck disable=SC2034 # read by the eval'd condition in crt_wait_for
  stamp="$(opt @crash-saved-at)"
  # shellcheck disable=SC2016 # expanded by eval in crt_wait_for
  crt_wait_for "$1" '[[ -n "$(opt @crash-saved-at)" && "$(opt @crash-saved-at)" != "$stamp" ]]' \
    "$((INTERVAL * 10 + 30))"
}

# loop_count — autosave loops started from this test's temp root: process trees whose command
# names crash-autosave.sh under $CRT_TMP (a run-shell `sh -c` wrapper and its bash count as one).
# Needles go through the environment so this awk never matches itself.
loop_count() {
  ps -axo pid=,ppid=,command= | NEEDLE_DIR="$CRT_TMP/" NEEDLE_CMD="crash-autosave.sh" awk '
    index($0, ENVIRON["NEEDLE_DIR"]) && index($0, ENVIRON["NEEDLE_CMD"]) { parent[$1] = $2 }
    END { n = 0; for (p in parent) if (!(parent[p] in parent)) n++; print n }'
}

# start_loop — start the loop as the config would (run-shell -b inherits $TMUX of the server).
start_loop() {
  crt_tmux set -g @resurrect-hook-post-save-all "$S/crash-save-post.sh"
  crt_tmux set -g @crash-autosave-interval "$INTERVAL"
  crt_tmux run-shell -b "$S/crash-autosave.sh"
}

# --- server A: no clean-exit marker, last -> FAKE at boot ---------------------------------
printf 'pane\tfake\t1\nstate\tfake\n' >"$CRT_RESURRECT_DIR/$FAKE"
ln -fs "$FAKE" "$CRT_RESURRECT_DIR/last"
crt_start main
sleep 1 # let the pane shell settle so saves of the same layout compare equal
start_loop

# shellcheck disable=SC2016 # expanded by eval in crt_wait_for
crt_wait_for "boot sets @crash-last-exit" '[[ -n "$(opt @crash-last-exit)" ]]' || true
# shellcheck disable=SC2016
crt_wait_for "first save relinks last" '[[ -n "$(last_target)" && "$(last_target)" != "$FAKE" ]]' || true

assert_eq "boot without clean-exit marker: @crash-last-exit=unplanned" "unplanned" "$(opt @crash-last-exit)"
cand="$(opt @crash-restore-candidate)"
assert_eq "boot pins @crash-restore-candidate to last's target at start" "$FAKE" "${cand##*/}"
first="$(last_target)"
assert_eq "the loop's first save relinks last to a new snapshot" "yes" \
  "$([[ -n "$first" && "$first" != "$FAKE" ]] && echo yes || echo "no: last -> '$first'")"

# AC1: unchanged layout, no client -> no new snapshot over 3 intervals.
# Counts are taken only right after a post-save hook ran (see wait_next_save), never mid-save.
saves=0
wait_next_save "a save completes after the first relink" || true
count="$(snap_count)"
wait_next_save "interval 1 save" && saves=$((saves + 1)) || true
wait_next_save "interval 2 save" && saves=$((saves + 1)) || true
wait_next_save "interval 3 save" && saves=$((saves + 1)) || true
assert_eq "the loop completed a save in each of 3 intervals" "3" "$saves"
assert_eq "3 intervals with no layout change add no snapshot" "$count" "$(snap_count)"
assert_eq "no layout change keeps last's target" "$first" "$(last_target)"

# AC1: a split-window -> exactly one new snapshot within 2 intervals, last complete.
# Wait for last's target to change (resurrect relinks after the file is complete), then for the next
# hook stamp so the count is not taken while a save is mid-flight.
crt_tmux split-window -t main
want=$((count + 1))
# shellcheck disable=SC2016
crt_wait_for "last relinked after split-window" '[[ -n "$(last_target)" && "$(last_target)" != "$first" ]]' \
  "$((INTERVAL * 2 * 10 + 20))" || true
second="$(last_target)"
wait_next_save "a save completes after the relink" || true
assert_eq "split-window: exactly one new snapshot within 2 intervals" "$want" "$(snap_count)"
assert_eq "split-window: last points to the new snapshot" "yes" \
  "$([[ -n "$second" && "$second" != "$first" ]] && echo yes || echo "no: last -> '$second'")"
assert_eq "split-window: last's target is complete (has the state line)" "yes" \
  "$([[ "$second" != "$FAKE" ]] && grep "^state" "$CRT_RESURRECT_DIR/$second" >/dev/null 2>&1 && echo yes || echo "no: last -> '$second'")"
cand="$(opt @crash-restore-candidate)"
assert_eq "later saves relink last, candidate still names the boot target" "$FAKE" "${cand##*/}"

# AC2: starting the loop again (config reload) keeps exactly one loop
assert_eq "one loop process runs for the server" "1" "$(loop_count)"
crt_tmux run-shell -b "$S/crash-autosave.sh"
sleep "$((INTERVAL + 1))"
assert_eq "second start (reload): still exactly one loop process" "1" "$(loop_count)"

# AC3: server killed -> the loop exits within one interval
crt_tmux kill-server
# shellcheck disable=SC2016
crt_wait_for "loop exits after kill-server" '[[ "$(loop_count)" == 0 ]]' "$((INTERVAL * 10 + 10))" || true
assert_eq "server killed: no crash-autosave.sh process remains after one interval" "0" "$(loop_count)"

# --- server B: clean-exit marker present at boot ------------------------------------------
: >"$CRT_RESURRECT_DIR/clean-exit"
crt_start main
start_loop
# shellcheck disable=SC2016
crt_wait_for "boot sets @crash-last-exit" '[[ -n "$(opt @crash-last-exit)" ]]' || true
assert_eq "boot with clean-exit marker: @crash-last-exit=clean" "clean" "$(opt @crash-last-exit)"
assert_eq "boot deletes the clean-exit marker" "gone" \
  "$([[ -e "$CRT_RESURRECT_DIR/clean-exit" ]] && echo present || echo gone)"
crt_tmux kill-server

# --- server C: session-closed hook writes the marker only when no session remains ---------
EXIT_DIR="$CRT_TMP/r-exit"
mkdir -p "$EXIT_DIR"
crt_start one
crt_tmux new-session -d -s two
crt_tmux set -g @resurrect-dir "$EXIT_DIR"
crt_tmux set-hook -g session-closed "run-shell '$S/crash-exit-mark.sh'"
crt_tmux kill-session -t one
sleep 1
assert_eq "one of two sessions closed: no clean-exit file" "absent" \
  "$([[ -e "$EXIT_DIR/clean-exit" ]] && echo present || echo absent)"
crt_tmux kill-session -t two
# shellcheck disable=SC2016
crt_wait_for "clean-exit after the last session" '[[ -e "$EXIT_DIR/clean-exit" ]]' 30 || true
assert_eq "last session closed: clean-exit file exists" "present" \
  "$([[ -e "$EXIT_DIR/clean-exit" ]] && echo present || echo absent)"

crt_finish
