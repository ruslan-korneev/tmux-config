#!/usr/bin/env bash
# Save the tmux layout now through tmux-resurrect's save.sh (quiet). resurrect then runs the
# post-save-all hook (crash-save-post.sh), which writes the pi mapping and stamps @crash-saved-at.
# A held save lock (<resurrect-dir>/crash-save.lock) means another save runs: skip, write nothing.
#
# Usage:
#   ~/.config/tmux/scripts/crash-save.sh                        # from a shell inside tmux
#   run-shell -b '~/.config/tmux/scripts/crash-save.sh'         # from tmux
#   crash-save.sh quiet          # as @resurrect-save-script-path (continuum); the argument is ignored
#
# Requires: tmux, the tmux-resurrect plugin under the global TMUX_PLUGIN_MANAGER_PATH
# (default ~/.config/tmux/plugins/). Talks to the server named by $TMUX. Platform: any, bash 3.2+.
# Exit codes: 0 saved, or skipped because the lock is held; 1 resurrect save.sh missing or failed.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/crash-lib.sh
source "$HERE/crash-lib.sh"

plugins="$(tmux show-environment -g TMUX_PLUGIN_MANAGER_PATH 2>/dev/null || true)"
case "$plugins" in
  TMUX_PLUGIN_MANAGER_PATH=*) plugins="${plugins#TMUX_PLUGIN_MANAGER_PATH=}" ;;
  *) plugins="$HOME/.config/tmux/plugins/" ;;
esac
save="${plugins%/}/tmux-resurrect/scripts/save.sh"
if [[ ! -f "$save" ]]; then
  echo "crash-save: resurrect save.sh not found at $save (TMUX_PLUGIN_MANAGER_PATH=$plugins)" >&2
  echo "fix: install tmux-resurrect with tpm (prefix + I)" >&2
  exit 1
fi

dir="$(crash_dir)"
mkdir -p "$dir"
crash_lock "$dir" || exit 0
trap 'crash_unlock "$dir"' EXIT

# resurrect names snapshots per second and deletes a new one equal to last's target: a save in
# the same second as last's snapshot overwrites it and then deletes it, leaving last dangling.
# Wait (under 1 s) until the second differs from last's and no snapshot of this second exists.
last="$(crash_last_target "$dir")"
last="${last##*/}"
while now="tmux_resurrect_$(date +%Y%m%dT%H%M%S).txt"; [[ "$now" == "$last" || -e "$dir/$now" ]]; do
  sleep 0.2
done

"$save" quiet
