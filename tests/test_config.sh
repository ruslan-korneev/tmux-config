#!/usr/bin/env bash
# shellcheck disable=SC2016 # crt_wait_for conditions are single-quoted on purpose: eval expands them
# tests/test_config.sh — pins T7: the crash-restore wiring in the full config.
#   - tmux.conf runs tpm after sourcing tmux-status-bar.conf, then points
#     @resurrect-save-script-path (continuum's save) at crash-save.sh (F3); prefix C-s = crash-save.sh +
#     refresh-client -S; prefix C-r = display-popup with crash-restore-screen.sh '#{client_name}'
#     (both bound after tpm, so resurrect's C-s/C-r are replaced);
#   - tmux-persistency.conf: @resurrect-hook-post-save-all crash-save-post.sh, @crash-autosave-interval 60,
#     the autosave loop started by the config, session-closed -> crash-exit-mark.sh,
#     client-attached -> crash-attach.sh; continuum boot/restore stay off;
#   - tmux-status-bar.conf: status-right holds #(crash-age.sh) before the clock;
#   - README.md: a crash-restore section;
#   - tests/lib.sh cleanup: no crash-autosave.sh / crash-lazy.sh process outlives a test.
# This file loads the config WITH the autosave loop (CRT_CONFIG_AUTOSAVE=1, see tests/lib.sh).
# Not covered: continuum's own status-right interpolation (inert while another tmux server runs,
# continuum.tmux:21-28), the r/s/S/R bindings (tests/test_baseline.sh), the screen's choices
# themselves (tests/test_screen.sh), whether status-right is visible (status-right-length).
#
# Usage: bash tests/test_config.sh
# Exit codes: 0 all assertions passed; 1 any failed; 2 missing prerequisite.

set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=tests/lib.sh
source "$HERE/lib.sh"

command -v fzf >/dev/null 2>&1 || { echo "fzf not found" >&2; exit 2; }

CRT_CONFIG_AUTOSAVE=1 crt_setup
cd "$CRT_TMP" # keys typed into a shell never run in the worktree

# --- helpers --------------------------------------------------------------------------------

opt() {
  crt_tmux show -gqv "$1" 2>/dev/null || true
}

last_target() {
  if [[ -L "$CRT_RESURRECT_DIR/last" ]]; then readlink "$CRT_RESURRECT_DIR/last"; fi
}

sessions() {
  crt_tmux list-sessions -F '#{session_name}' | LC_ALL=C sort | tr '\n' ' '
}

key() {
  env -u TMUX tmux -L "$CRT_OUTER" send-keys "$@"
}

menu_shown() {
  [[ "$(crt_capture)" == *"[a] Restore all"* ]]
}

# as_server CMD... — run CMD as run-shell would (TMUX names the current isolated server).
as_server() {
  local sock spid
  sock="$(crt_tmux display -p '#{socket_path}')"
  spid="$(crt_tmux display -p '#{pid}')"
  env TMUX="$sock,$spid,0" HOME="$CRT_HOME" PATH="$CRT_BIN:$PATH" "$@"
}

# pi_mark PANE NAME — the pi extension's pane contract on PANE.
pi_mark() {
  mkdir -p "$CRT_TMP/sess"
  : >"$CRT_TMP/sess/$2.jsonl"
  crt_tmux set -p -t "$1" @pi_session "$CRT_TMP/sess/$2.jsonl"
  crt_tmux set -p -t "$1" @pi_cwd "$CRT_TMP"
  crt_tmux set -p -t "$1" @pi_name "$2"
  crt_tmux set -p -t "$1" @pi_turn idle
}

yes_no() {
  if "$@"; then echo yes; else echo no; fi
}

# --- AC1 (static): tpm runs after tmux-status-bar.conf is sourced ---------------------------
CONF="$CRT_WORKTREE/tmux.conf"
TPM_LINE="$(awk '/^[[:space:]]*run(-shell)? .*tpm\/tpm/ { print NR; exit }' "$CONF")"
BAR_LINE="$(awk '/^[[:space:]]*source(-file)? .*tmux-status-bar\.conf/ { print NR; exit }' "$CONF")"
assert_eq "tmux.conf: an active tpm run line exists and comes after sourcing tmux-status-bar.conf (tpm:${TPM_LINE:-none} bar:${BAR_LINE:-none})" \
  "yes" "$([[ -n "$TPM_LINE" && -n "$BAR_LINE" ]] && ((TPM_LINE > BAR_LINE)) && echo yes || echo no)"

# --- server A: the full config with its autosave loop ---------------------------------------
crt_start alpha

# --- AC1: autosave from the config, with no client ------------------------------------------
# The config loads before the first session exists, so the loop's first round may find 0 sessions
# and skip: the first snapshot is due within one interval (60 s) plus slack. Waiting for the hook's
# stamp too means that save has finished, so the next save here does not race it.
crt_wait_for "config autosave writes a snapshot" '[[ -n "$(last_target)" && -n "$(opt @crash-saved-at)" ]]' 750 || true
assert_eq "config autosave: no client is attached" "" "$(crt_tmux list-clients)"
assert_eq "config autosave: a snapshot appears without a client" "yes" \
  "$(yes_no test -n "$(last_target)")"
assert_eq "config autosave: the post-save hook stamped @crash-saved-at" "yes" \
  "$([[ "$(opt @crash-saved-at)" =~ ^[0-9]+$ ]] && echo yes || echo no)"
assert_eq "@crash-autosave-interval is 60" "60" "$(opt @crash-autosave-interval)"
assert_contains "@resurrect-hook-post-save-all runs crash-save-post.sh" "scripts/crash-save-post.sh" \
  "$(opt @resurrect-hook-post-save-all)"
assert_contains "session-closed hook runs crash-exit-mark.sh" "crash-exit-mark.sh" \
  "$(crt_tmux show-hooks -g session-closed 2>&1)"
assert_contains "client-attached hook runs crash-attach.sh" "crash-attach.sh" \
  "$(crt_tmux show-hooks -g client-attached 2>&1)"
assert_eq "continuum boot stays off" "off" "$(opt @continuum-boot)"
assert_eq "continuum restore stays off" "off" "$(opt @continuum-restore)"

STATUS_RIGHT="$(crt_tmux show -gv status-right)"
assert_contains "status-right holds the crash-age.sh segment" "scripts/crash-age.sh" "$STATUS_RIGHT"
assert_contains "status-right keeps the clock" "%H:%M" "$STATUS_RIGHT"
AGE_AT="${STATUS_RIGHT%%crash-age.sh*}"
CLOCK_AT="${STATUS_RIGHT%%%H:%M*}"
assert_eq "status-right: the age segment comes before the clock" "yes" \
  "$([[ "$STATUS_RIGHT" == *crash-age.sh* ]] && ((${#AGE_AT} < ${#CLOCK_AT})) && echo yes || echo no)"

# --- AC6 + F3: continuum's save path is crash-save.sh, safe back-to-back ---------------------
# continuum runs "$(@resurrect-save-script-path) quiet" (continuum_save.sh). Two runs back-to-back,
# right after the config autosave, land in the same second as last's target unless crash-save.sh
# guards it; either way last must resolve to a snapshot with its mapping.
SAVE_PATH="$(opt @resurrect-save-script-path)"
assert_contains "@resurrect-save-script-path names crash-save.sh (continuum saves take the lock)" \
  "scripts/crash-save.sh" "$SAVE_PATH"
# continuum quotes the path, so a quoted '~/...' in tmux.conf would never expand: pin it absolute.
assert_eq "@resurrect-save-script-path is absolute and executable" yes \
  "$([[ "$SAVE_PATH" == /* && -x "$SAVE_PATH" ]] && echo yes || echo "no: $SAVE_PATH")"
crt_tmux new-window -t alpha
crt_tmux new-session -d -s beta
pi_mark alpha:2 atlas
pi_mark beta:1 boreas
crt_tmux set -gu @crash-saved-at
# Run it as continuum does: "$path" quiet, no shell tilde expansion.
as_server "$SAVE_PATH" quiet
as_server "$SAVE_PATH" quiet
SAVED="$(last_target)"
assert_eq "configured save script twice back-to-back: last resolves to an existing snapshot" "yes" \
  "$([[ -n "$SAVED" && -f "$CRT_RESURRECT_DIR/$SAVED" ]] && echo yes || echo "no: last -> '$SAVED'")"
assert_eq "save.sh: post-save hook stamps @crash-saved-at" "yes" \
  "$([[ "$(opt @crash-saved-at)" =~ ^[0-9]+$ ]] && echo yes || echo no)"
assert_eq "save.sh: post-save hook writes the mapping <last>.pi" "yes" \
  "$(yes_no test -f "$CRT_RESURRECT_DIR/$SAVED.pi")"
assert_contains "save.sh: the mapping holds the marked pane alpha:2" "$CRT_TMP/sess/atlas.jsonl" \
  "$(cat "$CRT_RESURRECT_DIR/$SAVED.pi" 2>/dev/null || true)"
assert_contains "save.sh: the mapping holds the marked pane beta:1" "$CRT_TMP/sess/boreas.jsonl" \
  "$(cat "$CRT_RESURRECT_DIR/$SAVED.pi" 2>/dev/null || true)"

# --- AC2: the save and restore keys ---------------------------------------------------------
assert_contains "prefix C-s runs crash-save.sh" "crash-save.sh" "$(crt_tmux list-keys -T prefix C-s 2>&1)"
assert_contains "prefix C-s refreshes the status line" "refresh-client -S" "$(crt_tmux list-keys -T prefix C-s 2>&1)"
assert_contains "prefix C-r opens a popup" "display-popup" "$(crt_tmux list-keys -T prefix C-r 2>&1)"
assert_contains "prefix C-r runs crash-restore-screen.sh" "crash-restore-screen.sh" "$(crt_tmux list-keys -T prefix C-r 2>&1)"
assert_contains "prefix C-r passes the invoking client" "#{client_name}" "$(crt_tmux list-keys -T prefix C-r 2>&1)"

crt_attach alpha
sleep 1 # the client-attached hook runs; no candidate on this server, so no popup
crt_tmux set -gu @crash-saved-at
key C-e C-s
crt_wait_for "prefix C-s saves" '[[ -n "$(opt @crash-saved-at)" ]]' 50 || true
assert_eq "prefix C-s: a save runs at once (@crash-saved-at stamped)" "yes" \
  "$([[ "$(opt @crash-saved-at)" =~ ^[0-9]+$ ]] && echo yes || echo no)"
assert_eq "prefix C-s: crash-age.sh prints 'saved 0 min ago'" "saved 0 min ago" \
  "$(as_server "$CRT_ROOT/scripts/crash-age.sh" 2>&1)"

key C-e C-r
crt_wait_for "prefix C-r opens the restore screen" 'menu_shown' || true
assert_eq "prefix C-r: the restore screen opens" "open" "$(menu_shown && echo open || echo closed)"
key s
crt_wait_for "restore screen closes on s" '! menu_shown' || true
assert_eq "prefix C-r then s: nothing is restored" "alpha beta " "$(sessions)"

# --- external kill: unplanned, the snapshot stays unrestored --------------------------------
env -u TMUX tmux -L "$CRT_OUTER" kill-server >/dev/null 2>&1 || true # nested client goes away
crt_wait_for "client detached" '[[ -z "$(crt_tmux list-clients 2>/dev/null)" ]]' || true
CAND="$(last_target)"
crt_tmux kill-server
sleep 1 # a session-closed hook would write the marker within this
assert_eq "derived: external kill-server writes no clean-exit marker" "no" \
  "$(yes_no test -e "$CRT_RESURRECT_DIR/clean-exit")"
TS="${CAND#tmux_resurrect_}"
CAND_TIME="${TS:0:4}-${TS:4:2}-${TS:6:2} ${TS:9:2}:${TS:11:2}"

# --- AC5 + AC4: fresh server after reboot, first attach shows the restore screen ------------
crt_start fresh
START_S="$(date +%s)"
crt_wait_for "boot sets @crash-last-exit" '[[ -n "$(opt @crash-last-exit)" ]]' 50 || true
assert_eq "boot: @crash-last-exit=unplanned" "unplanned" "$(opt @crash-last-exit)"
assert_eq "boot: @crash-restore-candidate pins the unrestored snapshot" "$CAND" "$(basename "$(opt @crash-restore-candidate)")"
sleep "$((5 - ($(date +%s) - START_S)))" 2>/dev/null || true
assert_eq "fresh server keeps only its starting session with 1 window after 5 s" "fresh 1" \
  "$(crt_tmux list-sessions -F '#{session_name} #{session_windows}')"

crt_attach fresh
crt_wait_for "restore screen on first attach" 'menu_shown' 50 || true
SCREEN_TEXT="$(crt_capture)"
assert_contains "first attach: screen shows the snapshot time" "$CAND_TIME" "$SCREEN_TEXT"
assert_contains "first attach: screen shows the session count" "2 sessions" "$SCREEN_TEXT"
assert_contains "first attach: screen shows the agent count" "2 pi agents" "$SCREEN_TEXT"
assert_contains "first attach: choice Restore all" "[a] Restore all" "$SCREEN_TEXT"
assert_contains "first attach: choice Pick" "[p] Pick" "$SCREEN_TEXT"
assert_contains "first attach: choice Skip" "[s] Skip" "$SCREEN_TEXT"
sleep 1 # a premature restore would land here
assert_eq "first attach: nothing is restored before a choice" "fresh " "$(sessions)"
key s
crt_wait_for "restore screen closes on s" '! menu_shown' || true
crt_tmux kill-server

# --- AC7: README ----------------------------------------------------------------------------
README="$CRT_WORKTREE/README.md"
# the section: from the first heading naming crash restore to the next heading of the same or higher level
SECTION="$(awk '
  /^#+[[:space:]]/ {
    level = index($0, " ") - 1
    if (inside && level <= start) exit
    if (!inside && tolower($0) ~ /crash.restore/) { inside = 1; start = level }
  }
  inside { print }' "$README")"
assert_eq "README: has a crash-restore section" "yes" "$(yes_no test -n "$SECTION")"
assert_eq "README section: names the save key prefix + C-s" "yes" \
  "$(printf '%s' "$SECTION" | grep -E '(prefix|C-e)[^[:alnum:]]*C-s' >/dev/null && echo yes || echo no)"
assert_eq "README section: names the restore key prefix + C-r" "yes" \
  "$(printf '%s' "$SECTION" | grep -E '(prefix|C-e)[^[:alnum:]]*C-r' >/dev/null && echo yes || echo no)"
assert_contains "README section: option @crash-autosave-interval" "@crash-autosave-interval" "$SECTION"
assert_contains "README section: option @crash-restore-stagger" "@crash-restore-stagger" "$SECTION"
assert_contains "README section: the test command" "bash tests/run.sh" "$SECTION"
assert_contains "README section: the status age" "saved" "$SECTION"
assert_contains "README section: the pane contract @pi_session" "@pi_session" "$SECTION"
assert_contains "README section: links the pane contract doc" "pi/docs/tmux-restore.md" "$SECTION"

# --- AC8: no crash-autosave.sh / crash-lazy.sh process outlives a test ----------------------
fake="$CRT_TMP/fake"
mkdir -p "$fake"
cat >"$fake/test_fake_loops.sh" <<EOF
set -euo pipefail
source '$HERE/lib.sh'
crt_setup; crt_start
echo "\$CRT_TMP" >'$fake/tmp'
crt_tmux set -g @crash-autosave-interval 100
crt_tmux set -g @crash-restore-stagger 100
crt_tmux run-shell -b "\$CRT_ROOT/scripts/crash-autosave.sh"
crt_tmux set -p -t main:1 @pi_pending 1
crt_tmux set -p -t main:1 @pi_session "\$CRT_TMP/none.jsonl"
crt_tmux set -p -t main:1 @pi_cwd "\$CRT_TMP"
# as crash-restore.sh runs it: from a shell, so the pass is not a tmux job
env TMUX="\$(crt_tmux display -p '#{socket_path}'),\$(crt_tmux display -p '#{pid}'),0" "\$CRT_ROOT/scripts/crash-lazy.sh" run
sleep 1
ps -axo command= | NEEDLE="\$CRT_TMP/" awk 'index(\$0, ENVIRON["NEEDLE"]) && /crash-(autosave|lazy)\.sh/' >'$fake/before'
crt_finish
EOF

# loops_alive TMP — processes running crash-autosave.sh or crash-lazy.sh from TMP.
loops_alive() {
  ps -axo command= | NEEDLE="$1/" awk 'index($0, ENVIRON["NEEDLE"]) && /crash-(autosave|lazy)\.sh/'
}

CRT_SKIP_SHELLCHECK=1 bash "$HERE/run.sh" "$fake/test_fake_loops.sh" >/dev/null 2>&1 || true
FAKE_TMP="$(cat "$fake/tmp" 2>/dev/null || true)"
assert_contains "fixture: the fake test ran an autosave loop" "crash-autosave.sh" "$(cat "$fake/before" 2>/dev/null || true)"
assert_contains "fixture: the fake test ran a lazy pass" "crash-lazy.sh" "$(cat "$fake/before" 2>/dev/null || true)"
assert_eq "after the run no crash-autosave.sh / crash-lazy.sh process of its server survives" "" \
  "$([[ -n "$FAKE_TMP" ]] && loops_alive "$FAKE_TMP" || echo "fake tmp unknown")"

crt_finish
