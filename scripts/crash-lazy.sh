#!/usr/bin/env bash
# Start pi lazily in the panes crash-restore.sh marked @pi_pending=1 (pane options @pi_session and
# @pi_cwd say what to start). `run` starts the visible window's pending panes now, 0.3 s apart,
# installs temporary global hooks that start a window's pending panes when a client visits it, and
# starts one background pass (a `tmux run-shell -b` job, so it outlives the caller) that starts the
# rest @crash-restore-stagger seconds apart (default 3). The pass removes the hooks once nothing is pending, and exits when the server is gone.
# Every start goes through crash-pi-start.sh, claimed under the tmux lock channel `crash-lazy`, so a
# pane starts once even when a visit and the pass race; a pane killed before its turn is skipped.
#
# Usage:
#   ~/.config/tmux/scripts/crash-lazy.sh run [<session:window>]   # after marking panes (crash-restore.sh)
#   ~/.config/tmux/scripts/crash-lazy.sh visit <window>           # from the hooks
#   ~/.config/tmux/scripts/crash-lazy.sh pass                     # the background pass (spawned by run)
#
# Requires: tmux. Talks to the server named by $TMUX. Platform: any, bash 3.2+.
# Exit codes: 0 done; 2 bad arguments.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SELF="$HERE/crash-lazy.sh"
HOOKS=(after-select-window after-select-pane client-session-changed)
SLOT=91 # hook array index, so the user's own hooks stay untouched

# start_pane PANE_ID — start pi in the pane if it is still pending; true when it started.
start_pane() {
  local p="$1" ok=1 file cwd
  tmux wait-for -L crash-lazy
  if [[ "$(tmux show -pqv -t "$p" @pi_pending 2>/dev/null || true)" == 1 ]]; then
    file="$(tmux show -pqv -t "$p" @pi_session 2>/dev/null || true)"
    cwd="$(tmux show -pqv -t "$p" @pi_cwd 2>/dev/null || true)"
    tmux set -pu -t "$p" @pi_pending 2>/dev/null || true
    # the pane may die between the check and the respawn: then it is skipped
    if "$HERE/crash-pi-start.sh" "$p" "$file" "$cwd" 2>/dev/null; then ok=0; fi
  fi
  tmux wait-for -U crash-lazy
  return "$ok"
}

# pending_panes [TARGET] — pending pane ids in TARGET's window, or in the whole server without TARGET.
pending_panes() {
  local scope=(-a)
  if [[ -n "${1:-}" ]]; then scope=(-t "$1"); fi
  tmux list-panes "${scope[@]}" -F '#{pane_id} #{@pi_pending}' 2>/dev/null | awk '$2 == 1 { print $1 }' || true
}

# start_window TARGET — start the window's pending panes, 0.3 s apart.
start_window() {
  local p first=1
  for p in $(pending_panes "$1"); do
    if ((first == 0)); then sleep 0.3; fi
    if start_pane "$p"; then first=0; fi
  done
}

# pass_running — true when @crash-lazy-pid names a live process.
pass_running() {
  local pid
  pid="$(tmux show -gqv @crash-lazy-pid)"
  [[ -n "$pid" ]] && kill -0 "$pid" 2>/dev/null
}

case "${1:-}" in
  run)
    if [[ -n "${2:-}" ]]; then start_window "$2"; fi
    if [[ -z "$(pending_panes)" ]]; then exit 0; fi
    for h in "${HOOKS[@]}"; do
      tmux set-hook -g "${h}[$SLOT]" "run-shell -b \"'$SELF' visit '#{window_id}'\""
    done
    if pass_running; then exit 0; fi
    # a server job, so the pass outlives the caller's process tree (e.g. a display-popup closing)
    tmux run-shell -b "'$SELF' pass >/dev/null 2>&1"
    ;;
  visit)
    start_window "${2:?usage: crash-lazy.sh visit <window>}"
    ;;
  pass)
    if pass_running; then exit 0; fi # a racing run started one already
    tmux set -g @crash-lazy-pid "$$"
    stagger="$(tmux show -gqv @crash-restore-stagger || true)"
    while true; do
      sleep "${stagger:-3}"
      next="$(pending_panes | head -n 1)"
      if [[ -z "$next" ]]; then break; fi
      start_pane "$next" || true
    done
    for h in "${HOOKS[@]}"; do tmux set-hook -gu "${h}[$SLOT]" 2>/dev/null || true; done
    tmux set -gu @crash-lazy-pid 2>/dev/null || true
    ;;
  *)
    echo "usage: crash-lazy.sh run [<session:window>] | visit <window> | pass" >&2
    exit 2
    ;;
esac
