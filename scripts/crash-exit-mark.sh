#!/usr/bin/env bash
# session-closed hook: when no session remains, write <resurrect-dir>/clean-exit so the next server
# boot (crash-autosave.sh) records @crash-last-exit=clean. Closing a session while others remain writes nothing.
#
# Usage:
#   set-hook -g session-closed "run-shell '~/.config/tmux/scripts/crash-exit-mark.sh'"   # tmux config
#
# Requires: tmux; talks to the server named by $TMUX (inherited from run-shell). Platform: any, bash 3.2+.
# Exit codes: 0 marker written or not needed; non-zero the resurrect dir is not writable.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/crash-lib.sh
source "$HERE/crash-lib.sh"

if [[ -n "$(tmux list-sessions -F x 2>/dev/null || true)" ]]; then exit 0; fi
dir="$(crash_dir)"
mkdir -p "$dir"
: >"$dir/clean-exit"
