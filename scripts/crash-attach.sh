#!/usr/bin/env bash
# client-attached hook: open the restore screen (crash-restore-screen.sh) in a popup on the attaching
# client, only when @crash-restore-offered is unset, @crash-last-exit is not `clean` and the pinned
# @crash-restore-candidate snapshot exists and is complete. Blocks until the popup closes.
#
# Usage:
#   set-hook -g client-attached "run-shell -b '~/.config/tmux/scripts/crash-attach.sh #{client_name}'"
#
# Requires: tmux; talks to the server named by $TMUX. Platform: any, bash 3.2+.
# Exit codes: 0 done or nothing to offer; 2 bad arguments.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/crash-lib.sh
source "$HERE/crash-lib.sh"

client="${1:?usage: crash-attach.sh <client_name>}"

if [[ -n "$(tmux show -gqv @crash-restore-offered)" ]]; then exit 0; fi
if [[ "$(tmux show -gqv @crash-last-exit)" == clean ]]; then exit 0; fi
candidate="$(tmux show -gqv @crash-restore-candidate)"
if [[ -z "$candidate" ]] || ! crash_complete "$(crash_dir)/${candidate##*/}"; then exit 0; fi

tmux display-popup -c "$client" -w 80% -h 60% -E "$(printf '%q %q' "$HERE/crash-restore-screen.sh" "$client")"
