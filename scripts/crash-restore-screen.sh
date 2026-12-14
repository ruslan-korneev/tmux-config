#!/usr/bin/env bash
# Restore screen, meant to run in a popup: prints crash-summary.sh and waits for one key.
#   a   -> crash-restore.sh --visible <CLIENT's current session:window> all
#   p   -> fzf (multi-select) over the snapshot's session names -> crash-restore.sh sessions <picked>
#   s / Esc -> nothing
# Every choice sets @crash-restore-offered=1. Restore output (resurrect's "no current client" noise
# included) goes to <resurrect-dir>/crash-restore.log, never to the screen; a failed restore says so.
# No snapshot: shows "no snapshot to restore" and closes on any key.
#
# Usage:
#   tmux display-popup -c '#{client_name}' -E "~/.config/tmux/scripts/crash-restore-screen.sh '#{client_name}'"
#
# Requires: tmux, fzf (for Pick). Talks to the server named by $TMUX. Platform: any, bash 3.2+.
# Exit codes: 0 done (whatever was chosen); 1 the restore failed; 2 bad arguments.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/crash-lib.sh
source "$HERE/crash-lib.sh"

client="${1:?usage: crash-restore-screen.sh <client_name>}"

if ! "$HERE/crash-summary.sh"; then
  read -rsn1 _ || true
  exit 0
fi

while true; do
  read -rsn1 k || exit 0
  case "$k" in
    a | p | s | $'\e') break ;;
  esac
done
tmux set -g @crash-restore-offered 1

log="$(crash_dir)/crash-restore.log"
case "$k" in
  a)
    visible="$(tmux list-clients -F '#{client_name}	#{session_name}:#{window_index}' |
      awk -F '\t' -v c="$client" '$1 == c { print $2 }')"
    args=(all)
    if [[ -n "$visible" ]]; then args=(--visible "$visible" all); fi
    ;;
  p)
    picked=()
    while IFS= read -r n; do picked+=("$n"); done < <(
      "$HERE/crash-summary.sh" sessions | fzf -m --prompt='restore> ' --header='Tab: select, Enter: restore' || true
    )
    if ((${#picked[@]} == 0)); then exit 0; fi
    args=(sessions "${picked[@]}")
    ;;
  *) exit 0 ;;
esac

echo "restoring..."
if ! "$HERE/crash-restore.sh" "${args[@]}" >>"$log" 2>&1; then
  echo "restore failed, see $log"
  read -rsn1 _ || true
  exit 1
fi
