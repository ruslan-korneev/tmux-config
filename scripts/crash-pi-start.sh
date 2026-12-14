#!/usr/bin/env bash
# Resume pi in one restored pane: respawn TARGET in CWD running `pi --session FILE`, then a login
# shell (default-shell -l), so the pane stays open after pi exits. When FILE is missing, the pane
# becomes a login shell in CWD that first prints "pi session not found: FILE".
# The pane's current process is killed (respawn-pane -k); call it only on panes restore just made.
#
# Usage:
#   ~/.config/tmux/scripts/crash-pi-start.sh s1:1.1 /path/to/session.jsonl /path/to/cwd
#
# Requires: tmux, pi on the server's PATH. Talks to the server named by $TMUX.
# Platform: any, bash 3.2+.
# Exit codes: 0 pane respawned; 1 tmux failed; 2 missing argument.
# shellcheck disable=SC2016 # single-quoted $1/$2 expand in the pane's bash, not here
set -euo pipefail

target="${1:?usage: crash-pi-start.sh <target> <session file> <cwd>}"
file="${2:?usage: crash-pi-start.sh <target> <session file> <cwd>}"
cwd="${3:?usage: crash-pi-start.sh <target> <session file> <cwd>}"
shell="$(tmux show -gv default-shell)"

# Argv form (no shell string), so paths with spaces and quotes reach pi as one exact argument.
if [[ -f "$file" ]]; then
  first='pi --session "$1"'
else
  first='printf "pi session not found: %s\n" "$1"'
fi
tmux respawn-pane -k -t "$target" -c "$cwd" \
  bash -c "$first"'; exec "$2" -l' crash-pi-start "$file" "$shell"
