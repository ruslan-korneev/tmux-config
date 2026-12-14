#!/usr/bin/env bash
# shellcheck disable=SC2016 # crt_wait_for conditions are single-quoted on purpose: eval expands them
# tests/test_screen.sh — pins T6: the restore screen.
#   - scripts/crash-summary.sh (read-only, talks to $TMUX): snapshot time "YYYY-MM-DD HH:MM",
#     "<N> sessions", "<M> pi agents", with @crash-last-exit=unplanned "unplanned shutdown" plus the
#     agents saved busy (session:window.pane + name), then "[a] Restore all  [p] Pick  [s] Skip".
#   - scripts/crash-restore-screen.sh <client> (runs in a popup): a -> crash-restore.sh --visible
#     <client's window> all; p -> fzf (multi) over saved session names -> crash-restore.sh sessions ...;
#     s/esc -> nothing; each choice sets @crash-restore-offered=1; resurrect noise never on screen;
#     no snapshot -> "no snapshot to restore", closes on any key.
#   - scripts/crash-attach.sh <client> (client-attached hook): opens the screen on that client only
#     when @crash-restore-offered is unset, a candidate snapshot exists and @crash-last-exit != clean.
# The test sets the client-attached hook itself (`run-shell -b 'crash-attach.sh #{client_name}'`) and
# simulates the boot state (@crash-restore-candidate, @crash-last-exit) instead of running the loop.
# The popup is driven through a nested client (crt_attach): keys via the outer pane, screen via crt_capture.
# Snapshot fixture: s1 (2 windows), s2, s3; 4 mapped pi panes atlas (busy), boreas, cygnus (busy), draco;
# its file is named/dated 2025-03-14 09:15 and its state line says client s2 (so resurrect moves the
# client unless --visible brings it back). `last` points to a newer 1-session snapshot.
# B1: busy/idle come from @pi_turn (the fixture also sets @pi_state=think, tmux-status's option);
# after Restore all from the popup the staggered pass outlives the popup and starts every mapped pane.
# Not covered: config wiring / keys (T7), the lazy pi start details (tests/test_lazy.sh).
#
# Usage: bash tests/test_screen.sh
# Exit codes: 0 all assertions passed; 1 any failed; 2 missing prerequisite.

set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=tests/lib.sh
source "$HERE/lib.sh"

command -v fzf >/dev/null 2>&1 || { echo "fzf not found" >&2; exit 2; }

crt_setup
cd "$CRT_TMP" # servers start here: keys typed into a shell (no popup yet) never run in the worktree

SAVE="$CRT_ROOT/scripts/crash-save.sh"
POST="$CRT_ROOT/scripts/crash-save-post.sh"
SUMMARY="$CRT_ROOT/scripts/crash-summary.sh"
SCREEN="$CRT_ROOT/scripts/crash-restore-screen.sh"
ATTACH="$CRT_ROOT/scripts/crash-attach.sh"
REAL_TMUX="$(command -v tmux)"

assert_eq "crash-summary.sh exists and is executable" "yes" "$([[ -x "$SUMMARY" ]] && echo yes || echo no)"
assert_eq "crash-restore-screen.sh exists and is executable" "yes" "$([[ -x "$SCREEN" ]] && echo yes || echo no)"
assert_eq "crash-attach.sh exists and is executable" "yes" "$([[ -x "$ATTACH" ]] && echo yes || echo no)"

# --- fixtures: cwds and pi session files ----------------------------------------------------
W="$CRT_TMP/work"
mkdir -p "$W/s1-a" "$W/atlas" "$W/boreas" "$W/s2-a" "$W/cygnus" "$W/draco" "$CRT_TMP/sess"
for n in atlas boreas cygnus draco; do : >"$CRT_TMP/sess/$n.jsonl"; done

# --- source server: s1 (1: plain + atlas, 2: boreas), s2 (plain + cygnus), s3 (draco) ---------
crt_start scratch
SRC="$CRT_TMP/r-src"
mkdir -p "$SRC"
crt_tmux set -g @resurrect-hook-post-save-all "$POST"
crt_tmux set -g @resurrect-dir "$SRC"
crt_tmux new-session -d -s s1 -c "$W/s1-a"
crt_tmux split-window -h -t s1 -c "$W/atlas"
crt_tmux new-window -t s1 -c "$W/boreas"
crt_tmux new-session -d -s s2 -c "$W/s2-a"
crt_tmux split-window -h -t s2 -c "$W/cygnus"
crt_tmux new-session -d -s s3 -c "$W/draco"
crt_tmux kill-session -t scratch

pane_in() {
  crt_tmux list-panes -a -F '#{pane_id}	#{pane_current_path}' | awk -F '\t' -v d="$1" '$2 == d { print $1 }'
}
addr() {
  crt_tmux display -p -t "$1" '#{session_name}:#{window_index}.#{pane_index}'
}
sleep 1 # let the shells settle so pane_current_path is the start dir
pi_mark() {
  local p
  p="$(pane_in "$W/$1")"
  crt_tmux set -p -t "$p" @pi_session "$CRT_TMP/sess/$1.jsonl"
  crt_tmux set -p -t "$p" @pi_cwd "$W/$1"
  crt_tmux set -p -t "$p" @pi_name "$1"
  crt_tmux set -p -t "$p" @pi_turn "$2"
  crt_tmux set -p -t "$p" @pi_state think # tmux-status's own option on the same pane: never read
}
pi_mark atlas busy
pi_mark boreas idle
pi_mark cygnus busy
pi_mark draco idle
A_ATLAS="$(addr "$(pane_in "$W/atlas")")"
A_CYGNUS="$(addr "$(pane_in "$W/cygnus")")"

SRC_SOCK="$(crt_tmux display -p '#{socket_path}')"
SRC_PID="$(crt_tmux display -p '#{pid}')"
env TMUX="$SRC_SOCK,$SRC_PID,0" HOME="$CRT_HOME" PATH="$CRT_BIN:$PATH" "$SAVE"
SNAP="$(readlink "$SRC/last")"
[[ -f "$SRC/$SNAP" && -f "$SRC/$SNAP.pi" ]] || { echo "fixture: source save wrote no snapshot+mapping" >&2; exit 2; }
[[ "$(wc -l <"$SRC/$SNAP.pi" | tr -d ' ')" == 4 ]] || { echo "fixture: mapping does not hold 4 panes" >&2; exit 2; }
crt_tmux kill-server

CAND=tmux_resurrect_20250314T091500.txt # the candidate: 3 sessions, 4 agents, 2025-03-14 09:15
NEWER=tmux_resurrect_20250314T101500.txt # last: 1 session, no mapping — must not be summarised
CAND_TIME="2025-03-14 09:15"

# --- helpers --------------------------------------------------------------------------------

# fresh NAME — a fresh server (session "main", windows 1 and 2, window 2 current) with an empty
# resurrect dir DIR, @crash-restore-stagger=1; empties the pi log.
fresh() {
  crt_start main
  DIR="$CRT_TMP/r-$1"
  mkdir -p "$DIR"
  crt_tmux set -g @resurrect-dir "$DIR"
  crt_tmux set -g @crash-restore-stagger 1
  crt_tmux new-window -t main
  : >"$CRT_PI_LOG"
}

# boot_state EXIT — DIR holds the candidate (+ mapping) and a newer `last`; the server looks like the
# autosave boot ran: @crash-restore-candidate pinned, @crash-last-exit=EXIT.
boot_state() {
  local t=$'\t'
  sed "s/^state${t}.*/state${t}s2${t}s1/" "$SRC/$SNAP" >"$DIR/$CAND"
  cp "$SRC/$SNAP.pi" "$DIR/$CAND.pi"
  touch -t 202503140915.00 "$DIR/$CAND" "$DIR/$CAND.pi"
  grep -E "^(pane|window)${t}s1${t}|^state" "$SRC/$SNAP" >"$DIR/$NEWER"
  touch -t 202503141015.00 "$DIR/$NEWER"
  ln -s "$NEWER" "$DIR/last"
  crt_tmux set -g @crash-restore-candidate "$CAND"
  crt_tmux set -g @crash-last-exit "$1"
}

# run_summary — run crash-summary.sh as run-shell would; sets RC and OUT (stdout+stderr).
run_summary() {
  local sock spid
  sock="$(crt_tmux display -p '#{socket_path}')"
  spid="$(crt_tmux display -p '#{pid}')"
  RC=0
  OUT="$(env TMUX="$sock,$spid,0" HOME="$CRT_HOME" PATH="$CRT_BIN:$PATH" "$SUMMARY" 2>&1)" || RC=$?
}

# hook_attach — the client-attached hook T7 will wire: crash-attach.sh with the attaching client.
hook_attach() {
  crt_tmux set-hook -g client-attached "run-shell -b '$ATTACH #{client_name}'"
}

# attach — nested client on main; sets CLIENT.
attach() {
  crt_attach main
  CLIENT="$(crt_tmux list-clients -F '#{client_name}' | head -n 1)"
}

# detach — kill the outer server so the nested client goes away.
detach() {
  env -u TMUX tmux -L "$CRT_OUTER" kill-server >/dev/null 2>&1 || true # already gone is fine
  crt_wait_for "client detached" '[[ -z "$(crt_tmux list-clients 2>/dev/null)" ]]' || true
}

# open_screen — what the restore key does: the screen in a popup on CLIENT (display-popup blocks).
open_screen() {
  crt_tmux display-popup -c "$CLIENT" -E "$SCREEN '$CLIENT'" >/dev/null 2>&1 &
}

key() {
  env -u TMUX tmux -L "$CRT_OUTER" send-keys "$@"
}

menu_shown() {
  [[ "$(crt_capture)" == *"[a] Restore all"* ]]
}

sessions() {
  crt_tmux list-sessions -F '#{session_name}' | LC_ALL=C sort | tr '\n' ' '
}

client_at() {
  crt_tmux list-clients -F '#{session_name}:#{window_index}' | head -n 1
}

offered() {
  crt_tmux show -gqv @crash-restore-offered
}

# has_line_with A B TEXT — "yes" when one line of TEXT holds both A and B, else "no".
has_line_with() {
  if printf '%s\n' "$3" | grep -F -- "$1" | grep -F -- "$2" >/dev/null; then echo yes; else echo no; fi
}

lower() {
  printf '%s' "$1" | tr '[:upper:]' '[:lower:]'
}

# --- AC1 + AC2 (unplanned): summary of the candidate ----------------------------------------
fresh summary
boot_state unplanned
run_summary
assert_eq "summary: exit 0 (output: $OUT)" "0" "$RC"
assert_contains "summary: candidate snapshot time as YYYY-MM-DD HH:MM" "$CAND_TIME" "$OUT"
assert_contains "summary: 3 sessions (the candidate, not last)" "3 sessions" "$OUT"
assert_contains "summary: 4 pi agents" "4 pi agents" "$OUT"
assert_contains "summary: choice Restore all" "[a] Restore all" "$OUT"
assert_contains "summary: choice Pick" "[p] Pick" "$OUT"
assert_contains "summary: choice Skip" "[s] Skip" "$OUT"
assert_contains "unplanned: says unplanned shutdown" "unplanned shutdown" "$OUT"
assert_contains "unplanned: says busy" "busy" "$OUT"
assert_eq "unplanned: busy agent atlas listed as $A_ATLAS + name on one line" "yes" "$(has_line_with "$A_ATLAS" atlas "$OUT")"
assert_eq "unplanned: busy agent cygnus listed as $A_CYGNUS + name on one line" "yes" "$(has_line_with "$A_CYGNUS" cygnus "$OUT")"
assert_eq "summary is read-only: no session created" "main " "$(sessions)"
assert_eq "summary is read-only: @crash-restore-offered stays unset" "" "$(offered)"

# --- AC2 (clean): no unplanned text ---------------------------------------------------------
crt_tmux set -g @crash-last-exit clean
run_summary
assert_eq "clean summary: exit 0 (output: $OUT)" "0" "$RC"
assert_contains "clean summary: still prints the session count" "3 sessions" "$OUT"
assert_eq "clean summary: no 'unplanned' text" "no" "$([[ "$(lower "$OUT")" == *unplanned* ]] && echo yes || echo no)"
crt_tmux kill-server

# --- AC3 + AC4: popup on first attach, Skip, no popup on re-attach, key path still opens it --
fresh skip
boot_state unplanned
hook_attach
attach
crt_wait_for "restore popup on attach" 'menu_shown' || true
SCREEN_TEXT="$(crt_capture)"
assert_contains "attach: the popup shows the choices" "[a] Restore all" "$SCREEN_TEXT"
assert_contains "attach: the popup shows the session count" "3 sessions" "$SCREEN_TEXT"
assert_contains "attach: the popup shows the agent count" "4 pi agents" "$SCREEN_TEXT"
assert_contains "attach: the popup shows the snapshot time" "$CAND_TIME" "$SCREEN_TEXT"
assert_contains "attach: the popup says unplanned shutdown" "unplanned shutdown" "$SCREEN_TEXT"
assert_eq "attach: no snapshot session exists before a key is pressed" "main " "$(sessions)"
key s
crt_wait_for "popup closes on s" '! menu_shown' || true
sleep 1 # a wrong restore would land here
assert_eq "skip: the popup closes" "closed" "$(menu_shown && echo open || echo closed)"
assert_eq "skip: nothing is restored" "main " "$(sessions)"
assert_eq "skip: @crash-restore-offered=1" "1" "$(offered)"
detach
attach
sleep 2 # the hook would open the popup within this
assert_eq "skip: re-attach shows no restore popup" "closed" "$(menu_shown && echo open || echo closed)"
open_screen
crt_wait_for "screen via key path" 'menu_shown' || true
assert_eq "skip: crash-restore-screen.sh run directly still opens the screen" "open" "$(menu_shown && echo open || echo closed)"
key Escape
crt_wait_for "popup closes on esc" '! menu_shown' || true
sleep 1
assert_eq "esc: the popup closes" "closed" "$(menu_shown && echo open || echo closed)"
assert_eq "esc: nothing is restored" "main " "$(sessions)"
crt_tmux kill-server

# --- AC5: Pick -> fzf over saved sessions, only the chosen restore ---------------------------
fresh pick
boot_state unplanned
hook_attach
attach
crt_wait_for "restore popup on attach" 'menu_shown' || true
key p
crt_wait_for "fzf list of 3 sessions" '[[ "$(crt_capture)" == *"3/3"* ]]' || true
PICK_TEXT="$(crt_capture)"
assert_contains "pick: fzf lists 3 saved sessions" "3/3" "$PICK_TEXT"
assert_eq "pick: nothing restored while choosing" "main " "$(sessions)"
key -l s1
sleep 0.3
key Tab
sleep 0.3
key C-u
key -l s3
sleep 0.3
key Tab
sleep 0.3
key Enter
crt_wait_for "s1 and s3 restored" '[[ "$(sessions)" == *s1*s3* ]]' 80 || true
sleep 1 # a wrong s2 would land here
assert_eq "pick: only the chosen sessions s1 and s3 restore" "main s1 s3 " "$(sessions)"
assert_eq "pick: @crash-restore-offered=1" "1" "$(offered)"
crt_tmux kill-server

# --- AC6: Restore all -> --visible <client's window> all --------------------------------------
fresh all
boot_state unplanned
hook_attach
attach
crt_wait_for "restore popup on attach" 'menu_shown' || true
assert_eq "all: fixture: client is on main:2 before the choice" "main:2" "$(client_at)"
key a
crt_wait_for "s1 s2 s3 restored" '[[ "$(sessions)" == "main s1 s2 s3 " ]]' 100 || true
assert_eq "all: every saved session restores" "main s1 s2 s3 " "$(sessions)"
crt_wait_for "popup closes after restore" '! menu_shown' 50 || true
assert_eq "all: the client is back on its window main:2 (--visible)" "main:2" "$(client_at)"
assert_eq "all: @crash-restore-offered=1" "1" "$(offered)"
# B1: the popup has closed; every mapped pane sits in a window the client never visits (it stays on
# main:2), so all 4 must start through the staggered background pass (stagger 1 s).
crt_wait_for "4 mapped panes start after the popup closed" '[[ "$(wc -l <"$CRT_PI_LOG" | tr -d " ")" -ge 4 ]]' 150 || true
assert_eq "all: after the popup closes, pi starts in all 4 mapped panes of unvisited windows" "4" \
  "$(wc -l <"$CRT_PI_LOG" | tr -d ' ')"
assert_eq "all: after the popup closes, no pane stays @pi_pending=1" "" \
  "$(crt_tmux list-panes -a -F '#{pane_id} #{@pi_pending}' | awk '$2 == 1')"
crt_tmux kill-server

# --- AC9: resurrect's 'no current client' never reaches the screen ---------------------------
# A tmux shim on the server's PATH makes every switch-client print the noise resurrect produces.
cat >"$CRT_BIN/tmux" <<EOF
#!/usr/bin/env bash
if [[ "\${1:-}" == switch-client ]]; then echo "no current client" >&2; fi
exec '$REAL_TMUX' "\$@"
EOF
chmod +x "$CRT_BIN/tmux"
fresh noise
boot_state unplanned
hook_attach
attach
crt_wait_for "restore popup on attach" 'menu_shown' || true
SEEN="$CRT_TMP/screen-noise.txt"
: >"$SEEN"
key a
for _ in $(seq 1 60); do # sample the screen for 6 s while restore runs
  crt_capture >>"$SEEN"
  sleep 0.1
done
assert_eq "noise: fixture: restore all did run" "main s1 s2 s3 " "$(sessions)"
assert_eq "noise: 'no current client' never appears on the screen" "no" \
  "$(grep -F 'no current client' "$SEEN" >/dev/null && echo yes || echo no)"
crt_tmux kill-server
rm -f "$CRT_BIN/tmux"

# --- AC7: last exit clean -> no popup on attach -----------------------------------------------
fresh clean
boot_state clean
hook_attach
attach
sleep 2 # the hook would open the popup within this
assert_eq "clean exit: crash-attach.sh opens no popup" "closed" "$(menu_shown && echo open || echo closed)"
assert_eq "clean exit: nothing is restored" "main " "$(sessions)"
crt_tmux kill-server

# --- derived: no candidate snapshot -> no popup on attach -----------------------------------
fresh nocand
crt_tmux set -g @crash-last-exit unplanned
hook_attach
attach
sleep 2
assert_eq "no candidate: crash-attach.sh opens no popup" "closed" "$(menu_shown && echo open || echo closed)"
crt_tmux kill-server

# --- AC8: no candidate and no complete snapshot -> message, nothing restored, any key closes --
fresh empty
crt_tmux set -g @crash-last-exit unplanned
attach
open_screen
crt_wait_for "no-snapshot message" '[[ "$(crt_capture)" == *"no snapshot to restore"* ]]' || true
assert_contains "no snapshot: the screen says so" "no snapshot to restore" "$(crt_capture)"
key x
crt_wait_for "screen closes on any key" '[[ "$(crt_capture)" != *"no snapshot to restore"* ]]' || true
assert_eq "no snapshot: any key closes the screen" "closed" \
  "$([[ "$(crt_capture)" == *"no snapshot to restore"* ]] && echo open || echo closed)"
assert_eq "no snapshot: nothing is restored" "main " "$(sessions)"
crt_tmux kill-server

crt_finish
