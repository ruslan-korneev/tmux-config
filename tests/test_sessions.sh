#!/usr/bin/env bash
# shellcheck disable=SC2016 # crt_wait_for conditions are single-quoted on purpose: eval expands them
# tests/test_sessions.sh — pins session teardown from tmux-sessions.conf and scripts/notes.sh:
#   - detach-on-destroy off: a client whose session dies moves to the most recently active session;
#   - prefix X asks for confirmation, then kills the current session;
#   - scripts/notes.sh sets detach-on-destroy on for "notes", so its popup closes instead of hopping.
# Not covered: the confirm prompt's y/n keystroke itself (tmux's confirm-before).
#
# Usage: bash tests/test_sessions.sh
# Exit codes: 0 all assertions passed; 1 any failed; 2 missing prerequisite.

set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=tests/lib.sh
source "$HERE/lib.sh"

crt_setup
cd "$CRT_TMP"
crt_start alpha

client_session() {
  crt_tmux list-clients -F '#{session_name}' 2>/dev/null || true
}

assert_eq "detach-on-destroy is off (switch to the most recently active session)" "off" \
  "$(crt_tmux show -gv detach-on-destroy)"
assert_contains "prefix X asks before killing" "confirm-before" "$(crt_tmux list-keys -T prefix X 2>&1)"
assert_contains "prefix X kills the session" "kill-session" "$(crt_tmux list-keys -T prefix X 2>&1)"

# alpha < beta < gamma alphabetically; visit gamma last before beta, so gamma is most recent.
crt_tmux new-session -d -s beta
crt_tmux new-session -d -s gamma
crt_attach alpha
crt_tmux switch-client -t gamma
sleep 1.1 # session activity is tracked in seconds
crt_tmux switch-client -t beta
crt_wait_for "client on beta" '[[ "$(client_session)" == beta ]]' || true
crt_tmux kill-session -t beta
crt_wait_for "client moved" '[[ "$(client_session)" != beta ]]' || true
assert_eq "killing the client's session moves it to the most recently active one" "gamma" "$(client_session)"

# notes.sh: stub nvim so its windows stay alive; run as from a key binding inside the server.
printf '#!/bin/sh\nexec sleep 100000\n' >"$CRT_BIN/nvim"
chmod +x "$CRT_BIN/nvim"
sock="$(crt_tmux display -p '#{socket_path}')"
spid="$(crt_tmux display -p '#{pid}')"
env TMUX="$sock,$spid,0" HOME="$CRT_HOME" PATH="$CRT_BIN:$PATH" \
  "$CRT_ROOT/scripts/notes.sh" >/dev/null 2>&1 || true # switch-client may fail with no current client
assert_eq "notes session detaches its popup client when destroyed" "on" \
  "$(crt_tmux show -t notes -v detach-on-destroy 2>&1)"

crt_finish
