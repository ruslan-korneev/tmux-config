#!/usr/bin/env bash
# Status-line segment: age of the last crash-restore save, read from @crash-saved-at (epoch seconds).
# Read-only. Prints "✓" while the last save is ≤ 10 min old; "✗ Nm" in warning style when older
# (whole minutes, floor); "✗" in warning style when the option is unset, not a number, or the server is unreachable.
#
# Usage:
#   ~/.config/tmux/scripts/crash-age.sh                                   # prints tmux-styled text
#   set -g status-right '#(~/.config/tmux/scripts/crash-age.sh)'          # in a tmux .conf
#
# Requires: tmux; talks to the server named by $TMUX (set when run from #()). Platform: any, bash 3.2+.
# Exit codes: 0 always (a status segment must never fail).
set -euo pipefail

WARN='#[fg=red,bold]'

saved_at="$(tmux show -gqv @crash-saved-at 2>/dev/null || true)"

if [[ ! "$saved_at" =~ ^[0-9]+$ ]]; then
  printf '%s✗#[default]\n' "$WARN"
  exit 0
fi

minutes=$((($(date +%s) - 10#$saved_at) / 60))
if ((minutes > 10)); then
  printf '%s✗ %dm#[default]\n' "$WARN" "$minutes"
else
  printf '✓\n'
fi
