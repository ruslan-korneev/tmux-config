#!/usr/bin/env bash
# Read-only summary of the snapshot crash-restore.sh would restore: snapshot time, session count,
# pi-agent count; with @crash-last-exit=unplanned also "unplanned shutdown" and the agents that were
# busy at the last save (session:window.pane + name); then the restore-screen choices.
# Snapshot choice as crash-restore.sh: @crash-restore-candidate, else `last`, else the newest complete.
#
# Usage:
#   ~/.config/tmux/scripts/crash-summary.sh            # the summary
#   ~/.config/tmux/scripts/crash-summary.sh sessions   # only the saved session names, one per line
#
# Requires: tmux; talks to the server named by $TMUX. Platform: any, bash 3.2+.
# Exit codes: 0 printed a summary; 1 no snapshot to restore (says so on stdout).
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/crash-lib.sh
source "$HERE/crash-lib.sh"

# pick_snapshot DIR — same choice as crash-restore.sh; empty when no snapshot is complete.
pick_snapshot() {
  local dir="$1" name f
  for name in "$(tmux show -gqv @crash-restore-candidate)" "$(crash_last_target "$dir")"; do
    name="${name##*/}"
    if [[ -n "$name" ]] && crash_complete "$dir/$name"; then
      echo "$name"
      return
    fi
  done
  while IFS= read -r f; do
    if crash_complete "$f"; then
      echo "${f##*/}"
      return
    fi
  done < <(find "$dir" -maxdepth 1 -name 'tmux_resurrect_*.txt' | LC_ALL=C sort -r)
}

# saved_sessions FILE — the snapshot's session names, one per line, in first-seen order.
saved_sessions() {
  awk -F '\t' '$1 == "pane" && !seen[$2]++ { print $2 }' "$1"
}

dir="$(crash_dir)"
snap="$(pick_snapshot "$dir")"
if [[ -z "$snap" ]]; then
  echo "no snapshot to restore in $dir"
  exit 1
fi

if [[ "${1:-}" == sessions ]]; then
  saved_sessions "$dir/$snap"
  exit 0
fi

# tmux_resurrect_YYYYMMDDTHHMMSS.txt -> YYYY-MM-DD HH:MM
ts="${snap#tmux_resurrect_}"
when="${ts:0:4}-${ts:4:2}-${ts:6:2} ${ts:9:2}:${ts:11:2}"
sessions="$(saved_sessions "$dir/$snap" | wc -l | tr -d ' ')"
agents=0
busy=""
if [[ -f "$dir/$snap.pi" ]]; then
  agents="$(wc -l <"$dir/$snap.pi" | tr -d ' ')"
  busy="$(awk -F '\t' '$5 == "busy" { printf "  %s  %s\n", $1, $4 }' "$dir/$snap.pi")"
fi

echo "Snapshot $when: $sessions sessions, $agents pi agents"
if [[ "$(tmux show -gqv @crash-last-exit)" == unplanned ]]; then
  echo "Last exit: unplanned shutdown"
  if [[ -n "$busy" ]]; then
    echo "Agents busy at the last save:"
    printf '%s\n' "$busy"
  fi
fi
echo
echo "[a] Restore all  [p] Pick  [s] Skip"
