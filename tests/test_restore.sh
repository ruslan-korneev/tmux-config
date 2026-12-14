#!/usr/bin/env bash
# shellcheck disable=SC2016 # crt_wait_for conditions are single-quoted on purpose: eval expands them
# tests/test_restore.sh — pins T4: scripts/crash-restore.sh (`all` | `sessions <name>...`) picks a
# snapshot (@crash-restore-candidate -> last -> newest complete, i.e. with the final `state` line),
# restores the chosen sessions through resurrect restore.sh without killing anything, and starts
# pi in every mapped pane through scripts/crash-pi-start.sh <target> <session file> <cwd>:
# `pi --session <file>` in the cwd, then a login shell; a missing session file -> a shell that
# prints "pi session not found: <file>".
# The source snapshot is made by a real save (crash-save.sh + crash-save-post.sh) on a source server;
# each case restores it into a fresh isolated server.
# With no client and no --visible every start goes through T5's staggered pass, so each server here
# sets @crash-restore-stagger=1 and the pi-start waits allow for it. Also pins T5's skip: a pane that
# already exists at a mapped address keeps its id and process and gets no pi.
# Not covered: lazy start details / @pi_pending (tests/test_lazy.sh), the restore screen and keys
# (T6/T7), boot candidate recording (T6), stale lock (T2).
# B1: while a restore holds the save lock (real dir + its temp dir), a concurrent crash-save.sh
# writes nothing in either dir, and afterwards last still resolves to a complete snapshot.
#
# Usage: bash tests/test_restore.sh
# Exit codes: 0 all assertions passed; 1 any failed; 2 missing prerequisite.

set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=tests/lib.sh
source "$HERE/lib.sh"

crt_setup

SAVE="$CRT_ROOT/scripts/crash-save.sh"
POST="$CRT_ROOT/scripts/crash-save-post.sh"
RESTORE="$CRT_ROOT/scripts/crash-restore.sh"
PI_ARGV="$CRT_TMP/pi.argv"
PI_EXIT_FLAG="$CRT_TMP/pi.exit"

# Stub pi: keeps lib.sh's log line, also records cwd + exact argv (one record per run);
# exits at once when $PI_EXIT_FLAG exists, else sleeps like lib.sh's stub.
cat >"$CRT_BIN/pi" <<EOF
#!/usr/bin/env bash
ms="\$(perl -MTime::HiRes=time -e 'printf "%d", time*1000')"
printf '%s %s %s\n' "\$ms" "\$PWD" "\$*" >>'$CRT_PI_LOG'
rec="cwd=\$PWD|argc=\$#"
i=1
for a in "\$@"; do rec="\$rec|\$i=\$a"; i=\$((i + 1)); done
printf '%s\n' "\$rec" >>'$PI_ARGV'
if [[ -e '$PI_EXIT_FLAG' ]]; then exit 0; fi
exec sleep 100000
EOF
chmod +x "$CRT_BIN/pi"
: >"$PI_ARGV"

# --- fixtures: cwds and pi session files ----------------------------------------------------
W="$CRT_TMP/work"
D_S1A="$W/s1-a"
D_PI1="$W/pi-one"          # mapped s1 pane
D_S1W2="$W/s1-win2"
D_S2A="$W/s2-a"
D_PI2="$W/pi-two"          # mapped s2 pane
D_S2C="$W/s2-c"
D_PIQ="$W/it's a dir"      # mapped s3 pane: space + single quote
D_S3B="$W/s3-b"
mkdir -p "$D_S1A" "$D_PI1" "$D_S1W2" "$D_S2A" "$D_PI2" "$D_S2C" "$D_PIQ" "$D_S3B" "$CRT_TMP/sess"
F1="$CRT_TMP/sess/one.jsonl"
F2="$CRT_TMP/sess/two.jsonl"
FQ="$CRT_TMP/sess/o'neil file.jsonl"
: >"$F1"
: >"$F2"
: >"$FQ"

# --- source server: s1 (2 windows, 3 panes), s2 (3 panes), s3 (2 panes), 3 pi panes ----------
crt_start scratch
crt_tmux set -g @resurrect-hook-post-save-all "$POST"
SRC="$CRT_TMP/r-src"
mkdir -p "$SRC"
crt_tmux set -g @resurrect-dir "$SRC"
crt_tmux new-session -d -s s1 -c "$D_S1A"
crt_tmux split-window -h -t s1 -c "$D_PI1"
crt_tmux new-window -t s1 -c "$D_S1W2"
crt_tmux new-session -d -s s2 -c "$D_S2A"
crt_tmux split-window -v -t s2 -c "$D_PI2"
crt_tmux split-window -h -t s2 -c "$D_S2C"
crt_tmux new-session -d -s s3 -c "$D_PIQ"
crt_tmux split-window -h -t s3 -c "$D_S3B"
crt_tmux kill-session -t scratch # the snapshot holds exactly s1, s2, s3

# pane_at SESSION DIR — pane id of the pane started in DIR.
pane_at() {
  crt_tmux list-panes -s -t "$1" -F '#{pane_id}	#{pane_current_path}' | awk -F '\t' -v d="$2" '$2 == d { print $1 }'
}
addr() {
  crt_tmux display -p -t "$1" '#{session_name}:#{window_index}.#{pane_index}'
}
pi_mark() {
  crt_tmux set -p -t "$1" @pi_session "$2"
  crt_tmux set -p -t "$1" @pi_cwd "$3"
  crt_tmux set -p -t "$1" @pi_name "$4"
  crt_tmux set -p -t "$1" @pi_turn idle
}
sleep 1 # let the shells settle so pane_current_path is the start dir
p1="$(pane_at s1 "$D_PI1")"
p2="$(pane_at s2 "$D_PI2")"
pq="$(pane_at s3 "$D_PIQ")"
A_PI1="$(addr "$p1")"
A_PI2="$(addr "$p2")"
pi_mark "$p1" "$F1" "$D_PI1" one
pi_mark "$p2" "$F2" "$D_PI2" two
pi_mark "$pq" "$FQ" "$D_PIQ" quote

EXPECTED_PANES="$(crt_tmux list-panes -a -F '#{session_name}:#{window_index}.#{pane_index} #{pane_current_path}' | LC_ALL=C sort)"
EXPECTED_WINDOWS="$(crt_tmux list-windows -a -F '#{session_name}:#{window_index} #{window_layout}' | LC_ALL=C sort)"
EXPECTED_S13_PANES="$(printf '%s\n' "$EXPECTED_PANES" | grep -E '^s[13]:')"

SRC_SOCK="$(crt_tmux display -p '#{socket_path}')"
SRC_PID="$(crt_tmux display -p '#{pid}')"
env TMUX="$SRC_SOCK,$SRC_PID,0" HOME="$CRT_HOME" PATH="$CRT_BIN:$PATH" "$SAVE"
SNAP="$(readlink "$SRC/last")"
[[ -f "$SRC/$SNAP" && -f "$SRC/$SNAP.pi" ]] || { echo "fixture: source save wrote no snapshot+mapping" >&2; exit 2; }
crt_tmux kill-server

# --- helpers for the restore side -------------------------------------------------------------

# fresh NAME — a fresh server with only session "main", @resurrect-dir = a new empty dir; sets DIR.
fresh() {
  crt_start main
  DIR="$CRT_TMP/r-$1"
  mkdir -p "$DIR"
  crt_tmux set -g @resurrect-dir "$DIR"
  crt_tmux set -g @crash-restore-stagger 1
  : >"$CRT_PI_LOG"
  : >"$PI_ARGV"
}

# put_snap NAME [sed-expr] — copy the source snapshot into DIR as NAME; unchanged copies also
# get its mapping, copies rewritten by sed-expr get none (their addresses no longer match).
put_snap() {
  if [[ -n "${2:-}" ]]; then
    sed "$2" "$SRC/$SNAP" >"$DIR/$1"
  else
    cp "$SRC/$SNAP" "$DIR/$1"
    cp "$SRC/$SNAP.pi" "$DIR/$1.pi"
  fi
}

# truncate_snap NAME — drop the final `state` line (a save cut short).
truncate_snap() {
  grep -v '^state' "$DIR/$1" >"$DIR/$1.tmp"
  mv "$DIR/$1.tmp" "$DIR/$1"
}

# rename_s1 TO — sed expression renaming session s1 in pane/window/state lines.
rename_s1() {
  printf 's/\ts1\t/\t%s\t/' "$1"
}

# run_restore ARGS... — run crash-restore.sh as run-shell would; sets RC and OUT (stdout+stderr).
run_restore() {
  local sock spid
  sock="$(crt_tmux display -p '#{socket_path}')"
  spid="$(crt_tmux display -p '#{pid}')"
  RC=0
  OUT="$(env TMUX="$sock,$spid,0" HOME="$CRT_HOME" PATH="$CRT_BIN:$PATH" "$RESTORE" "$@" 2>&1)" || RC=$?
}

sessions() {
  crt_tmux list-sessions -F '#{session_name}' | LC_ALL=C sort | tr '\n' ' '
}

restored_panes() {
  crt_tmux list-panes -a -F '#{session_name}:#{window_index}.#{pane_index} #{pane_current_path}' |
    grep -v '^main:' | LC_ALL=C sort
}

restored_windows() {
  crt_tmux list-windows -a -F '#{session_name}:#{window_index} #{window_layout}' |
    grep -v '^main:' | LC_ALL=C sort
}

# pi_runs — "<cwd> <args>" per stub pi start, sorted.
pi_runs() {
  cut -d' ' -f2- "$CRT_PI_LOG" | LC_ALL=C sort
}

pi_count() {
  wc -l <"$CRT_PI_LOG" | tr -d ' '
}

is_shell() {
  [[ "$1" =~ ^-?(zsh|bash|sh)$ ]] && echo shell || echo "not a shell: '$1'"
}

pane_cmd() {
  crt_tmux display -p -t "$1" '#{pane_current_command}' 2>/dev/null || echo "<no pane $1>"
}

pane_path() {
  crt_tmux display -p -t "$1" '#{pane_current_path}' 2>/dev/null || echo "<no pane $1>"
}

# --- AC1 + AC7: restore all into a fresh server ---------------------------------------------
fresh all
put_snap "$SNAP"
ln -s "$SNAP" "$DIR/last"
run_restore all
assert_eq "restore all: exit 0 (output: $OUT)" "0" "$RC"
assert_eq "restore all: s1 s2 s3 created, starting session main kept" "main s1 s2 s3 " "$(sessions)"
assert_eq "restore all: every saved window has the saved window_layout" "$EXPECTED_WINDOWS" "$(restored_windows)"
crt_wait_for "3 pi starts" '[[ "$(pi_count)" -ge 3 ]]' 80 || true
assert_eq "restore all: every saved pane exists in its saved cwd" "$EXPECTED_PANES" "$(restored_panes)"
assert_eq "restore all: each mapped pane runs pi --session <file> in its @pi_cwd" \
  "$(printf '%s\n' "$D_PI1 --session $F1" "$D_PI2 --session $F2" "$D_PIQ --session $FQ" | LC_ALL=C sort)" \
  "$(pi_runs)"
assert_eq "restore all: @resurrect-dir is back to the real dir" "$DIR" "$(crt_tmux show -gv @resurrect-dir)"
assert_contains "path with space + single quote: cwd and file arrive exact, file is one argument" \
  "cwd=$D_PIQ|argc=2|1=--session|2=$FQ" "$(cat "$PI_ARGV")"
crt_tmux kill-server

# --- AC2: a mapped session file is gone -----------------------------------------------------
rm -f "$F2"
fresh missing
put_snap "$SNAP"
ln -s "$SNAP" "$DIR/last"
run_restore all
assert_eq "missing session file: restore exits 0 (output: $OUT)" "0" "$RC"
crt_wait_for "2 pi starts" '[[ "$(pi_count)" -ge 2 ]]' 80 || true
crt_wait_for "not-found message" \
  '[[ "$(crt_tmux capture-pane -p -J -t "$A_PI2" 2>/dev/null)" == *"pi session not found: $F2"* ]]' 80 || true
assert_contains "missing session file: pane shows the not-found message" \
  "pi session not found: $F2" "$(crt_tmux capture-pane -p -J -t "$A_PI2" 2>/dev/null || true)"
assert_eq "missing session file: pane is a shell" "shell" "$(is_shell "$(pane_cmd "$A_PI2")")"
assert_eq "missing session file: pane is in the saved cwd" "$D_PI2" "$(pane_path "$A_PI2")"
assert_eq "missing session file: the other mapped panes start pi" \
  "$(printf '%s\n' "$D_PI1 --session $F1" "$D_PIQ --session $FQ" | LC_ALL=C sort)" "$(pi_runs)"
assert_eq "missing session file: layout still restores" "$EXPECTED_PANES" "$(restored_panes)"
crt_tmux kill-server
: >"$F2"

# --- AC3: snapshot without a mapping file ---------------------------------------------------
fresh nomap
put_snap "$SNAP"
rm -f "$DIR/$SNAP.pi"
ln -s "$SNAP" "$DIR/last"
run_restore all
assert_eq "no mapping: restore exits 0 (output: $OUT)" "0" "$RC"
assert_eq "no mapping: layout restores" "$EXPECTED_PANES" "$(restored_panes)"
sleep 1 # give any (wrong) pi start time to log
assert_eq "no mapping: stub pi log is empty" "" "$(cat "$CRT_PI_LOG")"
crt_tmux kill-server

# --- AC4a: last -> complete A, newer truncated B -> restores A ------------------------------
A=tmux_resurrect_20250101T000000.txt
B=tmux_resurrect_20250101T000100.txt
fresh trunc-newer
put_snap "$A"
put_snap "$B" "$(rename_s1 btrunc)"
truncate_snap "$B"
ln -s "$A" "$DIR/last"
run_restore all
assert_eq "last complete, newer truncated: exit 0 (output: $OUT)" "0" "$RC"
assert_eq "last complete, newer truncated: restores last's snapshot A" "main s1 s2 s3 " "$(sessions)"
crt_tmux kill-server

# --- AC4b: last -> truncated -> the newest complete snapshot ---------------------------------
OLD=tmux_resurrect_20250101T000000.txt
MID=tmux_resurrect_20250101T000100.txt
NEW=tmux_resurrect_20250101T000200.txt
fresh trunc-last
put_snap "$OLD" "$(rename_s1 old1)"
put_snap "$MID"
put_snap "$NEW" "$(rename_s1 tlast)"
truncate_snap "$NEW"
ln -s "$NEW" "$DIR/last"
run_restore all
assert_eq "last truncated: exit 0 (output: $OUT)" "0" "$RC"
assert_eq "last truncated: restores the newest complete snapshot" "main s1 s2 s3 " "$(sessions)"
crt_tmux kill-server

# --- derived: @crash-restore-candidate wins over last ---------------------------------------
CAND=tmux_resurrect_20250101T000000.txt
LAST=tmux_resurrect_20250101T000100.txt
fresh candidate
put_snap "$CAND" "$(rename_s1 cand1)"
put_snap "$LAST"
ln -s "$LAST" "$DIR/last"
crt_tmux set -g @crash-restore-candidate "$DIR/$CAND"
run_restore all
assert_eq "candidate set: exit 0 (output: $OUT)" "0" "$RC"
assert_eq "candidate set: restores the candidate, not last" "cand1 main s2 s3 " "$(sessions)"
crt_tmux kill-server

# --- AC5: sessions s1 s3 --------------------------------------------------------------------
fresh pick
put_snap "$SNAP"
ln -s "$SNAP" "$DIR/last"
run_restore sessions s1 s3
assert_eq "sessions s1 s3: exit 0 (output: $OUT)" "0" "$RC"
assert_eq "sessions s1 s3: only s1 and s3 are created" "main s1 s3 " "$(sessions)"
assert_eq "sessions s1 s3: their panes restore in the saved cwds" "$EXPECTED_S13_PANES" "$(restored_panes)"
crt_wait_for "2 pi starts" '[[ "$(pi_count)" -ge 2 ]]' 80 || true
sleep 1.5 # a wrong third start would land here (one stagger later)
assert_eq "sessions s1 s3: pi starts only in their mapped panes" \
  "$(printf '%s\n' "$D_PI1 --session $F1" "$D_PIQ --session $FQ" | LC_ALL=C sort)" "$(pi_runs)"
crt_tmux kill-server

# --- AC6: an existing session with a saved name keeps its panes -----------------------------
fresh existing
put_snap "$SNAP"
ln -s "$SNAP" "$DIR/last"
crt_tmux new-session -d -s s1 -c "$W"
before="$(crt_tmux list-panes -a -F '#{pane_id} #{pane_pid}' | LC_ALL=C sort)"
run_restore all
assert_eq "existing session: exit 0 (output: $OUT)" "0" "$RC"
after="$(crt_tmux list-panes -a -F '#{pane_id} #{pane_pid}' | LC_ALL=C sort)"
assert_eq "existing session: every pre-existing pane keeps its id and process" "" \
  "$(LC_ALL=C comm -23 <(printf '%s\n' "$before") <(printf '%s\n' "$after"))"
assert_eq "existing session: missing saved sessions still restore" "main s1 s2 s3 " "$(sessions)"
crt_tmux kill-server

# --- T5: a pane already at a mapped address before restore is not respawned -----------------
fresh occupied
put_snap "$SNAP"
ln -s "$SNAP" "$DIR/last"
crt_tmux new-session -d -s s1 -c "$W"
crt_tmux split-window -h -t s1 -c "$W" # now A_PI1 exists before restore
before_pane="$(crt_tmux display -p -t "$A_PI1" '#{pane_id} #{pane_pid}' 2>/dev/null || echo "<no pane $A_PI1>")"
[[ "$before_pane" == %* ]] || { echo "fixture: no pane at mapped address $A_PI1 before restore" >&2; exit 2; }
run_restore all
assert_eq "occupied mapped address: restore exits 0 (output: $OUT)" "0" "$RC"
crt_wait_for "the other 2 pi starts" '[[ "$(pi_count)" -ge 2 ]]' 80 || true
sleep 1.5 # a wrong start at A_PI1 would land here (one stagger later)
assert_eq "occupied mapped address: the pane keeps its pane id and process" "$before_pane" \
  "$(crt_tmux display -p -t "$A_PI1" '#{pane_id} #{pane_pid}' 2>/dev/null || echo "<no pane $A_PI1>")"
assert_eq "occupied mapped address: pi is not started there, the other mapped panes start" \
  "$(printf '%s\n' "$D_PI2 --session $F2" "$D_PIQ --session $FQ" | LC_ALL=C sort)" "$(pi_runs)"
assert_eq "occupied mapped address: the pane is not marked @pi_pending" "" \
  "$(crt_tmux show -pqv -t "$A_PI1" @pi_pending 2>/dev/null || true)"
crt_tmux kill-server

# --- AC8: pi exits -> the pane stays open with a shell --------------------------------------
: >"$PI_EXIT_FLAG"
fresh piexit
put_snap "$SNAP"
ln -s "$SNAP" "$DIR/last"
run_restore sessions s1
assert_eq "pi exits: restore exits 0 (output: $OUT)" "0" "$RC"
crt_wait_for "pi start" '[[ "$(pi_count)" -ge 1 ]]' || true
crt_wait_for "shell after pi" '[[ "$(is_shell "$(pane_cmd "$A_PI1")")" == shell ]]' || true
assert_eq "pi exits: pi did run in the pane" "$D_PI1 --session $F1" "$(pi_runs)"
assert_eq "pi exits: the pane stays open with a shell" "shell" "$(is_shell "$(pane_cmd "$A_PI1")")"
assert_eq "pi exits: the pane is not dead" "0" "$(crt_tmux display -p -t "$A_PI1" '#{pane_dead}' 2>/dev/null || echo gone)"
assert_eq "pi exits: the shell is in the pi cwd" "$D_PI1" "$(pane_path "$A_PI1")"
crt_tmux kill-server
rm -f "$PI_EXIT_FLAG"

# --- AC9: no snapshot -----------------------------------------------------------------------
fresh empty
run_restore all
assert_eq "no snapshot: exit 1" "1" "$RC"
assert_contains "no snapshot: says so" "no snapshot to restore" "$OUT"
assert_eq "no snapshot: nothing created" "main " "$(sessions)"
crt_tmux kill-server

# --- derived failure path: only truncated snapshots -> nothing to restore -------------------
fresh only-trunc
put_snap "$SNAP"
truncate_snap "$SNAP"
ln -s "$SNAP" "$DIR/last"
run_restore all
assert_eq "only truncated snapshots: exit 1" "1" "$RC"
assert_contains "only truncated snapshots: says no snapshot" "no snapshot to restore" "$OUT"
assert_eq "only truncated snapshots: nothing created" "main " "$(sessions)"
crt_tmux kill-server

# --- B1: restore and save are exclusive ------------------------------------------------------
# A tmux shim on the restore's PATH parks the restore at the tmux calls whose argv matches the glob
# BLOCK_ON (recording that argv in restore.blocked) until the test drops a release file; every other
# call goes straight to the real tmux.
REAL_TMUX="$(command -v tmux)"
SHIM="$CRT_TMP/shim"
mkdir -p "$SHIM"
cat >"$SHIM/tmux" <<EOF
#!/usr/bin/env bash
# shellcheck disable=SC2053 # BLOCK_ON is a glob on purpose
if [[ "\$*" == \$BLOCK_ON ]]; then
  printf '%s\\n' "\$*" >'$CRT_TMP/restore.blocked'
  i=0
  while [[ ! -e '$CRT_TMP/restore.release' ]] && ((i < 300)); do sleep 0.1; i=\$((i + 1)); done
fi
exec '$REAL_TMUX' "\$@"
EOF
chmod +x "$SHIM/tmux"

# start_blocked_restore BLOCK_ON — crash-restore.sh all in the background, parked at BLOCK_ON.
start_blocked_restore() {
  local sock spid
  sock="$(crt_tmux display -p '#{socket_path}')"
  spid="$(crt_tmux display -p '#{pid}')"
  rm -f "$CRT_TMP/restore.blocked" "$CRT_TMP/restore.release" "$CRT_TMP/restore.rc"
  (
    rc=0
    env TMUX="$sock,$spid,0" HOME="$CRT_HOME" PATH="$SHIM:$CRT_BIN:$PATH" BLOCK_ON="$1" \
      "$RESTORE" all >"$CRT_TMP/restore.out" 2>&1 || rc=$?
    echo "$rc" >"$CRT_TMP/restore.rc"
  ) &
  crt_wait_for "restore parked at: $1" '[[ -e "$CRT_TMP/restore.blocked" ]]' 100 || true
}

finish_restore() {
  : >"$CRT_TMP/restore.release"
  crt_wait_for "restore finished" '[[ -s "$CRT_TMP/restore.rc" ]]' 150 || true
  wait || true
}

# run_save — crash-save.sh as run-shell would (plain PATH: the shim is the restore's only); sets SAVE_RC.
run_save() {
  local sock spid
  sock="$(crt_tmux display -p '#{socket_path}')"
  spid="$(crt_tmux display -p '#{pid}')"
  SAVE_RC=0
  env TMUX="$sock,$spid,0" HOME="$CRT_HOME" PATH="$CRT_BIN:$PATH" "$SAVE" >/dev/null 2>&1 || SAVE_RC=$?
}

snaps_in() {
  find "$1" -maxdepth 1 -name 'tmux_resurrect_*.txt' 2>/dev/null | wc -l | tr -d ' '
}

# last_complete — "ok" when DIR/last resolves to a snapshot with resurrect's final state line.
last_complete() {
  local t
  t="$(readlink "$DIR/last" 2>/dev/null || true)"
  if [[ -z "$t" ]]; then echo "no last"; return; fi
  if [[ ! -f "$DIR/$t" ]]; then echo "dangling: last -> $t"; return; fi
  if ! grep '^state' "$DIR/$t" >/dev/null; then echo "incomplete: $t"; return; fi
  echo ok
}

# Case 1: the save reads @resurrect-dir while restore has swapped it to its temp dir.
fresh excl-swapped
crt_tmux set -g @resurrect-hook-post-save-all "$POST"
put_snap "$SNAP"
ln -s "$SNAP" "$DIR/last"
real_before="$(snaps_in "$DIR")"
start_blocked_restore "set -g @resurrect-never-overwrite on"
assert_eq "exclusive (swapped): fixture: restore is parked with @resurrect-dir on its temp dir" "yes" \
  "$(d="$(crt_tmux show -gqv @resurrect-dir)"; [[ -e "$CRT_TMP/restore.blocked" && -n "$d" && "$d" != "$DIR" ]] && echo yes || echo "no: @resurrect-dir=$d")"
TMPD="$(crt_tmux show -gqv @resurrect-dir)"
tmp_before="$(snaps_in "$TMPD")"
crt_tmux set -g @crash-saved-at 999
run_save
assert_eq "exclusive (swapped): the concurrent save exits 0" "0" "$SAVE_RC"
assert_eq "exclusive (swapped): no snapshot appears in the restore's temp dir" "$tmp_before" "$(snaps_in "$TMPD")"
assert_eq "exclusive (swapped): no snapshot appears in the real dir" "$real_before" "$(snaps_in "$DIR")"
assert_eq "exclusive (swapped): last still points to the restored snapshot" "$SNAP" "$(readlink "$DIR/last" 2>/dev/null || true)"
assert_eq "exclusive (swapped): the skipped save leaves @crash-saved-at alone" "999" \
  "$(crt_tmux show -gv @crash-saved-at 2>/dev/null || true)"
finish_restore
assert_eq "exclusive (swapped): restore exits 0" "0" "$(cat "$CRT_TMP/restore.rc" 2>/dev/null || echo none)"
assert_eq "exclusive (swapped): @resurrect-dir is back on the real dir" "$DIR" "$(crt_tmux show -gqv @resurrect-dir)"
assert_eq "exclusive (swapped): after both finish, last resolves to a complete snapshot" "ok" "$(last_complete)"
run_save
assert_eq "exclusive (swapped): a save after the restore runs (lock released)" "0:ok:released" \
  "$SAVE_RC:$(last_complete):$([[ -e "$DIR/crash-save.lock" ]] && echo held || echo released)"
assert_eq "exclusive (swapped): the save after the restore restamps @crash-saved-at" "yes" \
  "$(v="$(crt_tmux show -gv @crash-saved-at 2>/dev/null || true)"; [[ "$v" =~ ^[0-9]+$ && "$v" != 999 ]] && echo yes || echo "no: $v")"
crt_tmux kill-server

# Case 2: the save reads @resurrect-dir before the swap (real dir, under the restore's lock).
fresh excl-real
crt_tmux set -g @resurrect-hook-post-save-all "$POST"
put_snap "$SNAP"
ln -s "$SNAP" "$DIR/last"
real_before="$(snaps_in "$DIR")"
start_blocked_restore "set -g @resurrect-dir *"
assert_eq "exclusive (real dir): fixture: restore is parked before the swap" "yes" \
  "$([[ -e "$CRT_TMP/restore.blocked" && "$(crt_tmux show -gqv @resurrect-dir)" == "$DIR" ]] && echo yes || echo no)"
TMPD="$(awk 'NR == 1 { print $NF }' "$CRT_TMP/restore.blocked" 2>/dev/null || true)"
assert_eq "exclusive (real dir): fixture: the restore's temp dir exists" "yes" "$([[ -n "$TMPD" && -d "$TMPD" ]] && echo yes || echo "no: '$TMPD'")"
tmp_before="$(snaps_in "$TMPD")" # restore's own filtered copy is already there
run_save
assert_eq "exclusive (real dir): the concurrent save exits 0" "0" "$SAVE_RC"
assert_eq "exclusive (real dir): no snapshot appears in the real dir" "$real_before" "$(snaps_in "$DIR")"
assert_eq "exclusive (real dir): no snapshot appears in the restore's temp dir" "$tmp_before" "$(snaps_in "$TMPD")"
assert_eq "exclusive (real dir): last still points to the restored snapshot" "$SNAP" "$(readlink "$DIR/last" 2>/dev/null || true)"
finish_restore
assert_eq "exclusive (real dir): restore exits 0" "0" "$(cat "$CRT_TMP/restore.rc" 2>/dev/null || echo none)"
assert_eq "exclusive (real dir): after both finish, last resolves to a complete snapshot" "ok" "$(last_complete)"
crt_tmux kill-server

crt_finish
