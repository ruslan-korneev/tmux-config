#!/usr/bin/env bash
# Autosave loop for one tmux server: runs crash-save.sh every @crash-autosave-interval seconds
# (default 60, re-read each round), skips rounds with 0 sessions, exits when its server is gone.
# One instance per server: the loop pid lives in @crash-autosave-pid; a second start exits at once.
# Boot (first loop on a fresh server, @crash-last-exit unset), before any save: pin last's target in
# @crash-restore-candidate, read and delete <resurrect-dir>/clean-exit, set @crash-last-exit=clean|unplanned.
#
# Usage:
#   run-shell -b '~/.config/tmux/scripts/crash-autosave.sh'     # from tmux config
#
# Requires: tmux; talks to the server named by $TMUX (inherited from run-shell). Platform: any, bash 3.2+.
# Exit codes: 0 server gone, or another loop already runs for this server.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/crash-lib.sh
source "$HERE/crash-lib.sh"

running="$(tmux show -gqv @crash-autosave-pid 2>/dev/null || true)"
if [[ -n "$running" ]] && kill -0 "$running" 2>/dev/null; then exit 0; fi
tmux set -g @crash-autosave-pid "$$" 2>/dev/null || exit 0

if [[ -z "$(tmux show -gqv @crash-last-exit)" ]]; then
  dir="$(crash_dir)"
  tmux set -g @crash-restore-candidate "$(crash_last_target "$dir")"
  exit_kind=unplanned
  if [[ -e "$dir/clean-exit" ]]; then
    rm -f "$dir/clean-exit"
    exit_kind=clean
  fi
  tmux set -g @crash-last-exit "$exit_kind"
fi

# The server is gone once `tmux show` fails.
while interval="$(tmux show -gqv @crash-autosave-interval 2>/dev/null)"; do
  if [[ -n "$(tmux list-sessions -F x 2>/dev/null || true)" ]]; then
    "$HERE/crash-save.sh" || true # a failed save must not stop the loop; the next round retries
  fi
  sleep "${interval:-60}"
done
