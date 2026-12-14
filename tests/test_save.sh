#!/usr/bin/env bash
# tests/test_save.sh — pins T1: scripts/crash-save.sh saves via resurrect save.sh, and the
# post-save-all hook scripts/crash-save-post.sh writes <last target>.pi (TSV of pi panes), prunes
# snapshots to the newest 50 (keeping last's target and @crash-restore-candidate) and stamps
# @crash-saved-at; a held save lock (<resurrect-dir>/crash-save.lock with a live pid in its `pid`
# file, or fresh without one) skips the save; a stale lock (dead pid, or no pid file and older than
# 5 minutes) is taken over and released (T2); a save in the same second as last's target never
# leaves last dangling or drops its mapping, and back-to-back saves keep last valid (F3).
# B1: mapping column 5 is the pane's @pi_turn (busy|idle); @pi_state belongs to tmux-status and is
# set to a foreign value (think) on every pi pane here, so it must never reach the mapping. The lock
# names its holder by pid + process start time: a live pid with a different start time (pid reused
# after a reboot) is stale, the live holder that wrote it is not, and an old-format pid file (pid
# only) older than 5 minutes is stale.
# Not covered: the autosave loop, boot/candidate recording, config wiring of the hook (T7), the C-s key.
#
# Usage: bash tests/test_save.sh
# Exit codes: 0 all assertions passed; 1 any failed; 2 missing prerequisite.

set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=tests/lib.sh
source "$HERE/lib.sh"

crt_setup
crt_start alpha

SAVE="$CRT_ROOT/scripts/crash-save.sh"
POST="$CRT_ROOT/scripts/crash-save-post.sh"
SOCK="$(crt_tmux display -p '#{socket_path}')"
SPID="$(crt_tmux display -p '#{pid}')"
TAB=$'\t'

crt_tmux set -g @resurrect-hook-post-save-all "$POST"

# run_save — run crash-save.sh as tmux's run-shell would (TMUX points at the test server).
# Sets RC, OUT (stdout+stderr), ERR (stderr only).
run_save() {
  local errf="$CRT_TMP/save.err"
  RC=0
  OUT="$(env TMUX="$SOCK,$SPID,0" HOME="$CRT_HOME" PATH="$CRT_BIN:$PATH" "$SAVE" 2>"$errf")" || RC=$?
  ERR="$(cat "$errf")"
  OUT="$OUT$ERR"
}

# use_dir NAME — point @resurrect-dir at a fresh empty dir; sets DIR.
use_dir() {
  DIR="$CRT_TMP/r-$1"
  mkdir -p "$DIR"
  crt_tmux set -g @resurrect-dir "$DIR"
}

snap_count() {
  find "$DIR" -maxdepth 1 -name 'tmux_resurrect_*.txt' | wc -l | tr -d ' '
}

last_target() {
  if [[ -L "$DIR/last" ]]; then readlink "$DIR/last"; fi
}

# addr PANE_ID — session:window.pane of a pane.
addr() {
  crt_tmux display -p -t "$1" '#{session_name}:#{window_index}.#{pane_index}'
}

# pi_mark PANE_ID SESSION_FILE CWD NAME TURN — set the pane contract options (@pi_turn = TURN), plus
# @pi_state=think as the tmux-status extension would write it on the same pane.
pi_mark() {
  crt_tmux set -p -t "$1" @pi_session "$2"
  crt_tmux set -p -t "$1" @pi_cwd "$3"
  crt_tmux set -p -t "$1" @pi_name "$4"
  crt_tmux set -p -t "$1" @pi_turn "$5"
  crt_tmux set -p -t "$1" @pi_state think
}

# --- layout: 3 sessions, pi in 3 of 6 panes -------------------------------------------------
crt_tmux new-window -t alpha
crt_tmux split-window -t alpha
crt_tmux new-session -d -s beta
crt_tmux new-session -d -s gamma
crt_tmux split-window -t gamma
p_a1="$(crt_tmux list-panes -t alpha -s -F '#{pane_id}' | sed -n 1p)"
p_a3="$(crt_tmux list-panes -t alpha -s -F '#{pane_id}' | sed -n 3p)"
p_g1="$(crt_tmux list-panes -t gamma -s -F '#{pane_id}' | sed -n 1p)"
pi_mark "$p_a1" /s/alpha-one.jsonl /w/alpha alpha-one idle
pi_mark "$p_a3" /s/alpha-three.jsonl /w/alpha3 alpha-three idle
pi_mark "$p_g1" "/s/gamma one.jsonl" "/tmp/with space/dir" "my pi name" busy
sleep 1 # let the pane shells settle so two saves of the same layout compare equal

# --- AC1 + AC4: mapping lists exactly the pi panes, TSV, spaces kept ------------------------
use_dir map
before="$(date +%s)"
run_save
after="$(date +%s)"
assert_eq "crash-save.sh exits 0" "0" "$RC"
first="$(last_target)"
assert_contains "save created a snapshot that last points to" "tmux_resurrect_" "$first"
expected="$(printf '%s\n' \
  "$(addr "$p_a1")${TAB}/s/alpha-one.jsonl${TAB}/w/alpha${TAB}alpha-one${TAB}idle" \
  "$(addr "$p_a3")${TAB}/s/alpha-three.jsonl${TAB}/w/alpha3${TAB}alpha-three${TAB}idle" \
  "$(addr "$p_g1")${TAB}/s/gamma one.jsonl${TAB}/tmp/with space/dir${TAB}my pi name${TAB}busy" |
  LC_ALL=C sort)"
mapping="$(LC_ALL=C sort "$DIR/$first.pi" 2>/dev/null || echo "<no $first.pi>")"
assert_eq "mapping lists exactly the pi panes as TSV (spaces in cwd/name kept)" "$expected" "$mapping"
assert_eq "mapping column 5 holds each pane's @pi_turn (idle idle busy by address)" \
  "$(printf '%s\n' "$(addr "$p_a1") idle" "$(addr "$p_a3") idle" "$(addr "$p_g1") busy" | LC_ALL=C sort)" \
  "$(awk -F '\t' '{ print $1, $5 }' "$DIR/$first.pi" 2>/dev/null | LC_ALL=C sort)"
assert_eq "mapping column 5 never holds tmux-status's @pi_state (think)" "" \
  "$(awk -F '\t' '$5 == "think"' "$DIR/$first.pi" 2>/dev/null)"
saved_at="$(crt_tmux show -gv @crash-saved-at 2>/dev/null || true)"
assert_eq "@crash-saved-at is the epoch of the save" "yes" \
  "$([[ "$saved_at" =~ ^[0-9]+$ ]] && ((saved_at >= before && saved_at <= after)) && echo yes || echo "no: '$saved_at' not in [$before,$after]")"

# --- AC2: unchanged layout -> no new snapshot, last kept, mapping rewritten, time restamped ---
count1="$(snap_count)"
pi_mark "$p_a1" /s/alpha-one.jsonl /w/alpha alpha-one busy
sleep 1
before="$(date +%s)"
run_save
after="$(date +%s)"
assert_eq "second save exits 0" "0" "$RC"
assert_eq "unchanged layout adds no snapshot file" "$count1" "$(snap_count)"
assert_eq "unchanged layout keeps last's target" "$first" "$(last_target)"
assert_contains "mapping is rewritten: alpha pane now busy" \
  "$(addr "$p_a1")${TAB}/s/alpha-one.jsonl${TAB}/w/alpha${TAB}alpha-one${TAB}busy" \
  "$(cat "$DIR/$first.pi" 2>/dev/null || true)"
saved_at="$(crt_tmux show -gv @crash-saved-at 2>/dev/null || true)"
assert_eq "@crash-saved-at is restamped by the no-change save" "yes" \
  "$([[ "$saved_at" =~ ^[0-9]+$ ]] && ((saved_at >= before && saved_at <= after)) && echo yes || echo "no: '$saved_at' not in [$before,$after]")"

# --- derived: no pi panes -> empty mapping, no stale rows ----------------------------------
for p in "$p_a1" "$p_a3" "$p_g1"; do crt_tmux set -p -u -t "$p" @pi_session; done
run_save
assert_eq "save with no pi panes exits 0" "0" "$RC"
assert_eq "mapping exists and is empty when no pane has @pi_session" "exists:" \
  "$([[ -f "$DIR/$(last_target).pi" ]] && echo "exists:$(cat "$DIR/$(last_target).pi")" || echo missing)"
pi_mark "$p_a1" /s/alpha-one.jsonl /w/alpha alpha-one idle

# --- AC3: 60 snapshots -> at most 50 remain, last + candidate kept, no orphan .pi -----------
use_dir prune
now="$(date +%s)"
i=0
while ((i < 60)); do
  name="$(printf 'tmux_resurrect_20000101T0000%02d.txt' "$i")"
  printf 'pane\tfake%s\t1\nstate\tfake%s\n' "$i" "$i" >"$DIR/$name"
  printf 'fake:1.1\t/s/%s\t/w\tn\tidle\n' "$i" >"$DIR/$name.pi"
  # recent mtimes (resurrect itself deletes files older than 30 days), ascending with the name
  perl -e '$t = shift; utime $t, $t, @ARGV' "$((now - 3600 + i * 10))" "$DIR/$name" "$DIR/$name.pi"
  i=$((i + 1))
done
ln -fs tmux_resurrect_20000101T000059.txt "$DIR/last"
candidate="tmux_resurrect_20000101T000000.txt" # the oldest: pruned unless protected
crt_tmux set -g @crash-restore-candidate "$DIR/$candidate"
crt_tmux new-window -t beta # layout differs from every fake -> the save adds a snapshot
run_save
assert_eq "save over 60 snapshots exits 0" "0" "$RC"
remaining="$(snap_count)"
assert_eq "at most 50 snapshots remain" "yes" "$( ((remaining <= 50)) && echo yes || echo "no: $remaining")"
newlast="$(last_target)"
assert_eq "last's target survives pruning" "yes" \
  "$([[ -n "$newlast" && -f "$DIR/$newlast" ]] && echo yes || echo "no: last -> '$newlast'")"
assert_eq "@crash-restore-candidate's target survives pruning" "yes" \
  "$([[ -f "$DIR/$candidate" ]] && echo yes || echo no)"
orphans=""
for f in "$DIR"/*.pi; do
  [[ -e "$f" ]] || continue
  [[ -f "${f%.pi}" ]] || orphans="$orphans $(basename "$f")"
done
assert_eq "no .pi file is left without its snapshot" "" "$orphans"

# --- AC5: held lock -> exit 0, nothing written -------------------------------------------
use_dir locked
pi_mark "$p_a1" /s/alpha-one.jsonl /w/alpha alpha-one idle
run_save # an unlocked first save, so there is a last + mapping to keep
locked_last="$(last_target)"
locked_count="$(snap_count)"
locked_map="$(cat "$DIR/$locked_last.pi" 2>/dev/null || true)"
crt_tmux set -g @crash-saved-at 111
mkdir "$DIR/crash-save.lock"
echo "$$" >"$DIR/crash-save.lock/pid" # held by a live process: this test
crt_tmux new-window -t gamma # a save would now add a snapshot
pi_mark "$p_a1" /s/alpha-one.jsonl /w/alpha alpha-one busy
run_save
assert_eq "save under a held lock exits 0" "0" "$RC"
assert_eq "held lock: no new snapshot" "$locked_count" "$(snap_count)"
assert_eq "held lock: last unchanged" "$locked_last" "$(last_target)"
assert_eq "held lock: mapping unchanged" "$locked_map" "$(cat "$DIR/$locked_last.pi" 2>/dev/null || true)"
assert_eq "held lock: @crash-saved-at unchanged" "111" "$(crt_tmux show -gv @crash-saved-at 2>/dev/null || true)"
assert_eq "held lock is not released by the skipped save" "yes" \
  "$([[ -d "$DIR/crash-save.lock" ]] && echo yes || echo no)"
rm -rf "${DIR:?}/crash-save.lock"

# --- T2: stale lock (holder dead, or no pid file and older than 5 min) is taken over -------
# lock_state — "released" when the lock dir is gone after the save.
lock_state() {
  if [[ -e "$DIR/crash-save.lock" ]]; then echo held; else echo released; fi
}

use_dir stale-pid
sleep 0 &
dead_pid=$!
wait "$dead_pid" || true # reaped: the pid names no process now
mkdir "$DIR/crash-save.lock"
echo "$dead_pid" >"$DIR/crash-save.lock/pid"
crt_tmux set -g @crash-saved-at 333
run_save
assert_eq "stale lock (dead pid): save exits 0" "0" "$RC"
assert_contains "stale lock (dead pid): the save runs and last points to a snapshot" "tmux_resurrect_" "$(last_target)"
assert_eq "stale lock (dead pid): @crash-saved-at is restamped" "yes" \
  "$(v="$(crt_tmux show -gv @crash-saved-at 2>/dev/null || true)"; [[ "$v" != 333 ]] && echo yes || echo "no: $v")"
assert_eq "stale lock (dead pid): the lock is released after the save" "released" "$(lock_state)"

use_dir stale-age
mkdir "$DIR/crash-save.lock" # no pid file, last touched 6 minutes ago
old=$(($(date +%s) - 360))
perl -e '$t = shift; utime $t, $t, @ARGV' "$old" "$DIR/crash-save.lock"
crt_tmux set -g @crash-saved-at 444
run_save
assert_eq "stale lock (no pid file, 6 min old): save exits 0" "0" "$RC"
assert_contains "stale lock (no pid file, 6 min old): the save runs" "tmux_resurrect_" "$(last_target)"
assert_eq "stale lock (no pid file, 6 min old): the lock is released after the save" "released" "$(lock_state)"

# --- B1: lock identity = pid + process start time --------------------------------------------
# hold_lock — a live process (HOLDER) takes the save lock in DIR through crash-lib.sh's crash_lock,
# so the pid file has whatever format crash_lock writes; it then sleeps holding it.
hold_lock() {
  bash -c 'source "$1"; crash_lock "$2" || exit 1; exec sleep 60' _ \
    "$CRT_ROOT/scripts/crash-lib.sh" "$DIR" &
  HOLDER=$!
  # shellcheck disable=SC2016 # expanded by eval in crt_wait_for
  crt_wait_for "holder wrote the lock's pid file" '[[ -s "$DIR/crash-save.lock/pid" ]]' || true
}

use_dir held-identity
pi_mark "$p_a1" /s/alpha-one.jsonl /w/alpha alpha-one idle
run_save
held_last="$(last_target)"
held_count="$(snap_count)"
crt_tmux set -g @crash-saved-at 666
hold_lock
crt_tmux new-window -t gamma # a save would now add a snapshot
run_save
assert_eq "lock held by its live writer (same pid + start time): save exits 0" "0" "$RC"
assert_eq "lock held by its live writer: no new snapshot" "$held_count" "$(snap_count)"
assert_eq "lock held by its live writer: last unchanged" "$held_last" "$(last_target)"
assert_eq "lock held by its live writer: @crash-saved-at unchanged" "666" \
  "$(crt_tmux show -gv @crash-saved-at 2>/dev/null || true)"
assert_eq "lock held by its live writer: the lock stays" "held" "$(lock_state)"
kill "$HOLDER" 2>/dev/null || true # already gone is fine
wait "$HOLDER" 2>/dev/null || true
rm -rf "${DIR:?}/crash-save.lock"

use_dir reused-pid
hold_lock
# pid reused after a reboot: the file now names a live process (this test, started earlier) while
# its start time is still the holder's.
assert_eq "fixture: this test process started at a different time than the holder" "yes" \
  "$([[ "$(ps -o lstart= -p $$)" != "$(ps -o lstart= -p "$HOLDER")" ]] && echo yes || echo no)"
OLD="$HOLDER" NEW="$$" perl -pi -e 's/^\Q$ENV{OLD}\E\b/$ENV{NEW}/ if $. == 1' "$DIR/crash-save.lock/pid"
kill "$HOLDER" 2>/dev/null || true # already gone is fine
wait "$HOLDER" 2>/dev/null || true
assert_eq "fixture: the lock's pid file now starts with this live test process's pid" "$$" \
  "$(awk 'NR == 1 { print $1 }' "$DIR/crash-save.lock/pid")"
crt_tmux set -g @crash-saved-at 777
run_save
assert_eq "stale lock (live pid, different start time): save exits 0" "0" "$RC"
assert_contains "stale lock (live pid, different start time): the save takes over the lock and runs" \
  "tmux_resurrect_" "$(last_target)"
assert_eq "stale lock (live pid, different start time): @crash-saved-at is restamped" "yes" \
  "$(v="$(crt_tmux show -gv @crash-saved-at 2>/dev/null || true)"; [[ "$v" =~ ^[0-9]+$ && "$v" != 777 ]] && echo yes || echo "no: $v")"
assert_eq "stale lock (live pid, different start time): the lock is released after the save" "released" "$(lock_state)"

use_dir old-format-old
mkdir "$DIR/crash-save.lock"
echo "$$" >"$DIR/crash-save.lock/pid" # old format: a live pid, no start time
old=$(($(date +%s) - 360))
perl -e '$t = shift; utime $t, $t, @ARGV' "$old" "$DIR/crash-save.lock/pid" "$DIR/crash-save.lock"
crt_tmux set -g @crash-saved-at 888
run_save
assert_eq "stale lock (old-format pid file, 6 min old, live pid): save exits 0" "0" "$RC"
assert_contains "stale lock (old-format pid file, 6 min old, live pid): the save runs" "tmux_resurrect_" "$(last_target)"
assert_eq "stale lock (old-format pid file, 6 min old, live pid): the lock is released after the save" \
  "released" "$(lock_state)"

use_dir fresh-nopid
mkdir "$DIR/crash-save.lock" # no pid file, fresh: a save that is just starting
run_save
assert_eq "fresh lock without pid file: save exits 0" "0" "$RC"
assert_eq "fresh lock without pid file: nothing written" "0" "$(snap_count)"
assert_eq "fresh lock without pid file: lock kept" "held" "$(lock_state)"
rm -rf "${DIR:?}/crash-save.lock"

# --- F3: same-second saves never leave last dangling ---------------------------------------
# resurrect names a snapshot by the second (helpers.sh resurrect_file_path) and deletes the new file
# when it equals last's target: a save in the same second as last's target overwrote that very file
# and then deleted it. crash-save.sh must not let save.sh run in last's second.

# next_second — sleep until a new wall-clock second starts; print it as resurrect names snapshots.
next_second() {
  local s
  s="$(date +%Y%m%dT%H%M%S)"
  while [[ "$(date +%Y%m%dT%H%M%S)" == "$s" ]]; do sleep 0.02; done
  date +%Y%m%dT%H%M%S
}

# just_saved — make last's target look like a save that finished in the current second: copy it
# (and its mapping) to tmux_resurrect_<now>.txt and point last there. Sets JUST.
just_saved() {
  local now src
  src="$(last_target)"
  now="$(next_second)"
  JUST="tmux_resurrect_$now.txt"
  cp "$DIR/$src" "$DIR/$JUST"
  cp "$DIR/$src.pi" "$DIR/$JUST.pi"
  ln -fs "$JUST" "$DIR/last"
}

# last_state — "ok" when last resolves to an existing snapshot that has its .pi mapping.
last_state() {
  local t
  t="$(last_target)"
  if [[ -z "$t" ]]; then echo "no last"; return; fi
  if [[ ! -f "$DIR/$t" ]]; then echo "dangling: last -> $t"; return; fi
  if [[ ! -f "$DIR/$t.pi" ]]; then echo "no mapping: $t.pi"; return; fi
  echo ok
}

use_dir same-second
pi_mark "$p_a1" /s/alpha-one.jsonl /w/alpha alpha-one idle
run_save # a real snapshot of this layout
just_saved
crt_tmux set -g @crash-saved-at 555
run_save # same second as last's target, layout unchanged
assert_eq "same second, unchanged layout: save exits 0" "0" "$RC"
assert_eq "same second, unchanged layout: last resolves to a snapshot with its .pi mapping" "ok" "$(last_state)"
assert_eq "same second, unchanged layout: @crash-saved-at is restamped" "yes" \
  "$(v="$(crt_tmux show -gv @crash-saved-at 2>/dev/null || true)"; [[ "$v" =~ ^[0-9]+$ && "$v" != 555 ]] && echo yes || echo "no: $v")"

use_dir same-second-change
run_save
just_saved
crt_tmux new-window -t beta # the next save differs from last's target
run_save # same second as last's target
assert_eq "same second, changed layout: save exits 0" "0" "$RC"
assert_eq "same second, changed layout: the earlier snapshot is kept" "yes" \
  "$([[ -f "$DIR/$JUST" ]] && echo yes || echo no)"
assert_eq "same second, changed layout: last points to a newer, distinct snapshot" "yes" \
  "$(t="$(last_target)"; [[ "$t" > "$JUST" ]] && echo yes || echo "no: last -> '$t', earlier $JUST")"
assert_eq "same second, changed layout: last resolves to a snapshot with its .pi mapping" "ok" "$(last_state)"

use_dir back-to-back
states=""
next_second >/dev/null # start at a second boundary: one save takes well under a second
for i in 1 2 3 4 5; do
  run_save
  states="$states$i:$RC:$(last_state) "
done
assert_eq "5 back-to-back saves: each exits 0 and leaves last resolving to a snapshot with its mapping" \
  "1:0:ok 2:0:ok 3:0:ok 4:0:ok 5:0:ok " "$states"

# --- AC6: missing resurrect plugin path -> exit 1, stderr names it, time unchanged ----------
use_dir missing
crt_tmux set-environment -g TMUX_PLUGIN_MANAGER_PATH "$CRT_TMP/no-such-plugins/"
crt_tmux set -g @crash-saved-at 222
run_save
assert_eq "missing resurrect plugin: exit 1" "1" "$RC"
assert_contains "missing resurrect plugin: stderr names the path" "$CRT_TMP/no-such-plugins/" "$ERR"
assert_eq "missing resurrect plugin: @crash-saved-at unchanged" "222" \
  "$(crt_tmux show -gv @crash-saved-at 2>/dev/null || true)"
assert_eq "missing resurrect plugin: no snapshot written" "0" "$(snap_count)"
crt_tmux set-environment -g TMUX_PLUGIN_MANAGER_PATH "$CRT_ROOT/plugins/"

crt_finish
