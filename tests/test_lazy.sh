#!/usr/bin/env bash
# shellcheck disable=SC2016 # crt_wait_for conditions are single-quoted on purpose: eval expands them
# tests/test_lazy.sh — pins T5: lazy, staggered pi start after restore.
# scripts/crash-restore.sh [--visible <session:window>] all|sessions ... marks every mapped pane it
# created @pi_pending=1 and hands them to scripts/crash-lazy.sh, which starts (via crash-pi-start.sh)
#   - the --visible window's mapped panes at once (0.3 s apart),
#   - a pending window's panes when a client visits it (temporary global hooks
#     after-select-window / after-select-pane / client-session-changed),
#   - the rest in a background pass, @crash-restore-stagger seconds apart,
# and removes its hooks once nothing is pending.
# B1: the pass survives a caller that exits right after restore returns (a pane or popup closing).
# Snapshot used by every case (7 mapped panes, each with its own cwd so the stub pi log names the pane):
#   s1:1 plain + P_S1W1 | s1:2 P_S1W2A + P_S1W2B | s2:1 P_S2W1A + P_S2W1B | s2:2 P_S2W2 | s3:1 plain + P_S3W1
# Not covered: the pre-existing-pane skip (tests/test_restore.sh), the restore screen and keys (T6/T7),
# the default stagger of 3 s (every case sets @crash-restore-stagger).
#
# Usage: bash tests/test_lazy.sh
# Exit codes: 0 all assertions passed; 1 any failed; 2 missing prerequisite.

set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=tests/lib.sh
source "$HERE/lib.sh"

crt_setup

SAVE="$CRT_ROOT/scripts/crash-save.sh"
POST="$CRT_ROOT/scripts/crash-save-post.sh"
RESTORE="$CRT_ROOT/scripts/crash-restore.sh"

# --- fixtures: one cwd + session file per mapped pane ---------------------------------------
W="$CRT_TMP/work"
D_S1A="$W/s1-plain"
D_S3A="$W/s3-plain"
P_S1W1="$W/pi-s1w1"
P_S1W2A="$W/pi-s1w2a"
P_S1W2B="$W/pi-s1w2b"
P_S2W1A="$W/pi-s2w1a"
P_S2W1B="$W/pi-s2w1b"
P_S2W2="$W/pi-s2w2"
P_S3W1="$W/pi-s3w1"
MAPPED=("$P_S1W1" "$P_S1W2A" "$P_S1W2B" "$P_S2W1A" "$P_S2W1B" "$P_S2W2" "$P_S3W1")
mkdir -p "$D_S1A" "$D_S3A" "${MAPPED[@]}" "$CRT_TMP/sess"

# --- source server --------------------------------------------------------------------------
crt_start scratch
SRC="$CRT_TMP/r-src"
mkdir -p "$SRC"
crt_tmux set -g @resurrect-hook-post-save-all "$POST"
crt_tmux set -g @resurrect-dir "$SRC"
crt_tmux new-session -d -s s1 -c "$D_S1A"
crt_tmux split-window -h -t s1:1 -c "$P_S1W1"
crt_tmux new-window -t s1 -c "$P_S1W2A"
crt_tmux split-window -h -t s1:2 -c "$P_S1W2B"
crt_tmux new-session -d -s s2 -c "$P_S2W1A"
crt_tmux split-window -h -t s2:1 -c "$P_S2W1B"
crt_tmux new-window -t s2 -c "$P_S2W2"
crt_tmux select-window -t s2:1
crt_tmux new-session -d -s s3 -c "$D_S3A"
crt_tmux split-window -h -t s3:1 -c "$P_S3W1"
crt_tmux kill-session -t scratch

# pane_in DIR — pane id (any session) whose cwd is DIR.
pane_in() {
  crt_tmux list-panes -a -F '#{pane_id}	#{pane_current_path}' | awk -F '\t' -v d="$1" '$2 == d { print $1 }'
}

sleep 1 # let the shells settle so pane_current_path is the start dir
for d in "${MAPPED[@]}"; do
  p="$(pane_in "$d")"
  f="$CRT_TMP/sess/${d##*/}.jsonl"
  : >"$f"
  crt_tmux set -p -t "$p" @pi_session "$f"
  crt_tmux set -p -t "$p" @pi_cwd "$d"
  crt_tmux set -p -t "$p" @pi_name "${d##*/}"
  crt_tmux set -p -t "$p" @pi_turn idle
done

SRC_SOCK="$(crt_tmux display -p '#{socket_path}')"
SRC_PID="$(crt_tmux display -p '#{pid}')"
env TMUX="$SRC_SOCK,$SRC_PID,0" HOME="$CRT_HOME" PATH="$CRT_BIN:$PATH" "$SAVE"
SNAP="$(readlink "$SRC/last")"
[[ -f "$SRC/$SNAP" && -f "$SRC/$SNAP.pi" ]] || { echo "fixture: source save wrote no snapshot+mapping" >&2; exit 2; }
[[ "$(wc -l <"$SRC/$SNAP.pi" | tr -d ' ')" == 7 ]] || { echo "fixture: mapping does not hold 7 panes" >&2; exit 2; }
crt_tmux kill-server

# --- helpers for the restore side -------------------------------------------------------------

# fresh NAME STAGGER — a fresh server (session "main") holding the source snapshot as last, with
# @crash-restore-stagger=STAGGER; empties the pi log.
fresh() {
  crt_start main
  DIR="$CRT_TMP/r-$1"
  mkdir -p "$DIR"
  cp "$SRC/$SNAP" "$SRC/$SNAP.pi" "$DIR/"
  ln -s "$SNAP" "$DIR/last"
  crt_tmux set -g @resurrect-dir "$DIR"
  crt_tmux set -g @crash-restore-stagger "$2"
  : >"$CRT_PI_LOG"
}

# run_restore ARGS... — run crash-restore.sh as run-shell would; sets RC, OUT and SECS (wall time).
run_restore() {
  local sock spid t0
  sock="$(crt_tmux display -p '#{socket_path}')"
  spid="$(crt_tmux display -p '#{pid}')"
  t0="$(date +%s)"
  RC=0
  OUT="$(env TMUX="$sock,$spid,0" HOME="$CRT_HOME" PATH="$CRT_BIN:$PATH" "$RESTORE" "$@" 2>&1)" || RC=$?
  SECS=$(($(date +%s) - t0))
}

# started DIR — how many times stub pi started with cwd DIR.
started() {
  awk -v d="$1" '$2 == d { n++ } END { print n + 0 }' "$CRT_PI_LOG"
}

pi_count() {
  wc -l <"$CRT_PI_LOG" | tr -d ' '
}

# started_dirs — sorted cwd of every stub pi start.
started_dirs() {
  awk '{ print $2 }' "$CRT_PI_LOG" | LC_ALL=C sort
}

# pending DIR — @pi_pending of the pane whose cwd is DIR.
pending() {
  local p
  p="$(pane_in "$1")"
  if [[ -z "$p" ]]; then echo "<no pane in $1>"; return; fi
  crt_tmux show -pqv -t "$p" @pi_pending
}

# min_gap [DIR...] — smallest gap (ms) between consecutive stub pi start timestamps, over all starts
# or only those whose cwd is one of DIR; "none" with fewer than 2 starts.
min_gap() {
  awk -v list="$*" '
    BEGIN { n = split(list, a, " "); for (i = 1; i <= n; i++) want[a[i]] = 1 }
    n == 0 || ($2 in want) { print $1 }' "$CRT_PI_LOG" | LC_ALL=C sort -n |
    awk 'NR > 1 { g = $1 - prev; if (min == "" || g < min) min = g } { prev = $1 } END { print (min == "" ? "none" : min) }'
}

# at_least MS VALUE — "ok" when VALUE is a number >= MS, else a readable mismatch.
at_least() {
  if [[ "$2" =~ ^[0-9]+$ ]] && (($2 >= $1)); then echo ok; else echo "min gap $2 ms < $1 ms"; fi
}

lazy_hooks() {
  crt_tmux show-hooks -g 2>/dev/null | grep 'crash-lazy' || true
}

sorted() {
  printf '%s\n' "$@" | LC_ALL=C sort
}

# --- AC1 + hooks while pending: --visible s1:2 starts only that window now --------------------
fresh visible 10
run_restore --visible s1:2 all
assert_eq "visible: restore exits 0 (output: $OUT)" "0" "$RC"
assert_eq "visible: restore returns without waiting for the background pass" "yes" \
  "$( ((SECS <= 5)) && echo yes || echo "no: took ${SECS}s")"
crt_wait_for "s1:2 mapped panes start" '[[ "$(started "$P_S1W2A")" -ge 1 && "$(started "$P_S1W2B")" -ge 1 ]]' 20 || true
assert_eq "visible: stub pi starts in s1:2's first mapped pane within 2 s" "1" "$(started "$P_S1W2A")"
assert_eq "visible: stub pi starts in s1:2's second mapped pane within 2 s" "1" "$(started "$P_S1W2B")"
assert_eq "visible: mapped panes of other windows have not started" "" \
  "$(started_dirs | grep -v -e "^$P_S1W2A\$" -e "^$P_S1W2B\$" || true)"
assert_eq "visible: s1:1 mapped pane is @pi_pending=1" "1" "$(pending "$P_S1W1")"
assert_eq "visible: s2:1 first mapped pane is @pi_pending=1" "1" "$(pending "$P_S2W1A")"
assert_eq "visible: s2:1 second mapped pane is @pi_pending=1" "1" "$(pending "$P_S2W1B")"
assert_eq "visible: s2:2 mapped pane is @pi_pending=1" "1" "$(pending "$P_S2W2")"
assert_eq "visible: s3:1 mapped pane is @pi_pending=1" "1" "$(pending "$P_S3W1")"
assert_eq "visible: a plain (unmapped) pane is not pending" "" "$(pending "$D_S3A")"
assert_contains "visible: while panes are pending, show-hooks -g lists a crash-lazy hook" "crash-lazy" "$(lazy_hooks)"
crt_tmux kill-server

# --- AC2: visiting a pending window starts its panes ------------------------------------------
fresh visit 10
crt_attach main
CLIENT="$(crt_tmux list-clients -F '#{client_name}' | head -n 1)"
run_restore --visible main:1 all
assert_eq "visit: restore exits 0 (output: $OUT)" "0" "$RC"
assert_eq "visit: fixture: the client is still on main after restore" "main" \
  "$(crt_tmux display -p -c "$CLIENT" '#{client_session}')"
sleep 0.5
assert_eq "visit: nothing starts before a visit (main:1 has no mapped pane)" "0" "$(pi_count)"
crt_tmux switch-client -c "$CLIENT" -t s2:1 || true # a missing s2 shows up in the asserts below
crt_wait_for "s2:1 starts on switch-client" '[[ "$(started "$P_S2W1A")" -ge 1 && "$(started "$P_S2W1B")" -ge 1 ]]' 10 || true
assert_eq "switch-client to s2:1: its first mapped pane starts within 1 s" "1" "$(started "$P_S2W1A")"
assert_eq "switch-client to s2:1: its second mapped pane starts within 1 s" "1" "$(started "$P_S2W1B")"
assert_eq "switch-client to s2:1: s2:2 is still pending" "1" "$(pending "$P_S2W2")"
assert_eq "switch-client to s2:1: s2:2 has not started" "0" "$(started "$P_S2W2")"
crt_tmux select-window -t s2:2 || true # same
crt_wait_for "s2:2 starts on select-window" '[[ "$(started "$P_S2W2")" -ge 1 ]]' 10 || true
assert_eq "select-window s2:2: its mapped pane starts within 1 s" "1" "$(started "$P_S2W2")"
assert_eq "visits start only the visited windows (s1 and s3 still waiting)" \
  "$(sorted "$P_S2W1A" "$P_S2W1B" "$P_S2W2")" "$(started_dirs)"
crt_tmux kill-server

# --- AC3 + AC5: stagger 1 s, 5 pending elsewhere, then hooks removed --------------------------
fresh stagger 1
run_restore --visible s1:2 all
assert_eq "stagger: restore exits 0 (output: $OUT)" "0" "$RC"
crt_wait_for "all 7 mapped panes start" '[[ "$(pi_count)" -ge 7 ]]' 150 || true
assert_eq "stagger: every mapped pane starts exactly once" "$(sorted "${MAPPED[@]}")" "$(started_dirs)"
# >= 900 ms: the stub's own log time adds process-spawn jitter on top of the 1 s stagger
assert_eq "stagger: the 5 background starts are >= 1 s apart" "ok" \
  "$(at_least 900 "$(min_gap "$P_S1W1" "$P_S2W1A" "$P_S2W1B" "$P_S2W2" "$P_S3W1")")"
assert_eq "stagger: no two stub-pi starts across all panes are within 200 ms" "ok" "$(at_least 200 "$(min_gap)")"
crt_wait_for "crash-lazy hooks removed" '[[ -z "$(lazy_hooks)" ]]' 30 || true
assert_eq "stagger: once every pending pane started, show-hooks -g lists no crash-lazy hook" "" "$(lazy_hooks)"
assert_eq "stagger: no pane is left @pi_pending=1" "" \
  "$(crt_tmux list-panes -a -F '#{pane_id} #{@pi_pending}' | awk '$2 == 1')"
crt_tmux kill-server

# --- AC4: no --visible (no client) -> every mapped pane goes through the staggered pass --------
fresh novisible 1
run_restore all
assert_eq "no --visible: restore exits 0 (output: $OUT)" "0" "$RC"
crt_wait_for "all 7 mapped panes start" '[[ "$(pi_count)" -ge 7 ]]' 150 || true
assert_eq "no --visible: every mapped pane starts exactly once" "$(sorted "${MAPPED[@]}")" "$(started_dirs)"
assert_eq "no --visible: all 7 starts are staggered >= 1 s apart" "ok" "$(at_least 900 "$(min_gap)")"
crt_wait_for "crash-lazy hooks removed" '[[ -z "$(lazy_hooks)" ]]' 30 || true
assert_eq "no --visible: hooks removed after the pass" "" "$(lazy_hooks)"
crt_tmux kill-server

# --- AC6: a pending pane killed before its turn is skipped ------------------------------------
fresh killed 1
run_restore all
assert_eq "killed pane: restore exits 0 (output: $OUT)" "0" "$RC"
victim="$(pane_in "$P_S2W1A")"
assert_eq "killed pane: s2:1's first mapped pane is pending right after restore" "1" "$(pending "$P_S2W1A")"
crt_tmux kill-pane -t "$victim" || true # its window-mate P_S2W1B shifts to the freed pane index
crt_wait_for "6 remaining panes start" '[[ "$(pi_count)" -ge 6 ]]' 150 || true
crt_wait_for "crash-lazy hooks removed" '[[ -z "$(lazy_hooks)" ]]' 30 || true
sleep 1.5 # a wrong extra start would land here
assert_eq "killed pane: the other 6 mapped panes each start exactly once, the killed one never" \
  "$(sorted "$P_S1W1" "$P_S1W2A" "$P_S1W2B" "$P_S2W1B" "$P_S2W2" "$P_S3W1")" "$(started_dirs)"
assert_eq "killed pane: the pass finishes and removes its hooks" "" "$(lazy_hooks)"
assert_eq "killed pane: the server still holds s1 s2 s3" "main s1 s2 s3 " \
  "$(crt_tmux list-sessions -F '#{session_name}' | LC_ALL=C sort | tr '\n' ' ')"
crt_tmux kill-server

# --- B1: restore from a short-lived parent that exits right after it returns ------------------
# The restore runs as the command of a pane that closes as soon as it returns (what a display-popup
# -E does when the screen exits): the background pass must not die with the caller's process tree.
# lazy_pid_alive — "alive" when @crash-lazy-pid names a live process, else what it holds.
lazy_pid_alive() {
  local pid
  pid="$(crt_tmux show -gqv @crash-lazy-pid 2>/dev/null || true)"
  if [[ -n "$pid" ]] && kill -0 "$pid" 2>/dev/null; then echo alive; else echo "not alive: @crash-lazy-pid='$pid'"; fi
}

fresh parent 1
crt_tmux new-window -d -t main "'$RESTORE' all"
crt_wait_for "restore restored s1 s2 s3" '[[ "$(crt_tmux list-sessions -F "#{session_name}" | LC_ALL=C sort | tr "\n" " ")" == "main s1 s2 s3 " ]]' 100 || true
crt_wait_for "the restore's pane closed (parent gone)" '[[ "$(crt_tmux list-windows -t main -F x | wc -l | tr -d " ")" == 1 ]]' 100 || true
assert_eq "short-lived parent: fixture: the restore's pane has closed" "1" \
  "$(crt_tmux list-windows -t main -F x | wc -l | tr -d ' ')"
sleep 1.5 # the caller's tree is gone; a pass tied to it would be dead by now
assert_eq "short-lived parent: @crash-lazy-pid is alive 1.5 s after the parent exits" "alive" "$(lazy_pid_alive)"
crt_wait_for "all 7 mapped panes start" '[[ "$(pi_count)" -ge 7 ]]' 150 || true
assert_eq "short-lived parent: every mapped pane starts exactly once through the pass" \
  "$(sorted "${MAPPED[@]}")" "$(started_dirs)"
assert_eq "short-lived parent: no pane is left @pi_pending=1" "" \
  "$(crt_tmux list-panes -a -F '#{pane_id} #{@pi_pending}' | awk '$2 == 1')"
crt_wait_for "crash-lazy hooks removed" '[[ -z "$(lazy_hooks)" ]]' 30 || true
assert_eq "short-lived parent: the pass finishes and removes its hooks" "" "$(lazy_hooks)"
crt_tmux kill-server

crt_finish
