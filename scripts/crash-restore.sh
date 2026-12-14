#!/usr/bin/env bash
# Restore tmux sessions from the crash snapshot and resume pi lazily in every mapped pane.
# Snapshot choice: @crash-restore-candidate, else `last`, else the newest complete snapshot
# (complete = has resurrect's final `state` line). The chosen sessions are restored by
# tmux-resurrect restore.sh against a temp resurrect dir holding only them, with
# @resurrect-never-overwrite on, so existing sessions and panes are never killed. Then every pane
# in <snapshot>.pi that restore created is marked @pi_pending=1 (with @pi_session/@pi_cwd) and handed
# to crash-lazy.sh (all under the save lock, so no save runs meanwhile): the --visible window starts now, the rest on visit or in a staggered pass.
#
# Usage:
#   ~/.config/tmux/scripts/crash-restore.sh all                              # every saved session
#   ~/.config/tmux/scripts/crash-restore.sh sessions s1 s3                   # only these
#   ~/.config/tmux/scripts/crash-restore.sh --visible s1:2 all               # start s1:2 at once
#
# Requires: tmux, the tmux-resurrect plugin under the global TMUX_PLUGIN_MANAGER_PATH
# (default ~/.config/tmux/plugins/). Talks to the server named by $TMUX. Platform: any, bash 3.2+.
# Exit codes: 0 restored; 1 no complete snapshot, or resurrect restore.sh missing; 2 bad arguments.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/crash-lib.sh
source "$HERE/crash-lib.sh"

visible=""
if [[ "${1:-}" == --visible ]]; then
  visible="${2:?usage: crash-restore.sh --visible <session:window> all | sessions <name>...}"
  shift 2
fi

case "${1:-}" in
  all) picked=() ;;
  sessions)
    shift
    picked=("$@")
    ((${#picked[@]})) || { echo "usage: crash-restore.sh sessions <name>..." >&2; exit 2; }
    ;;
  *)
    echo "usage: crash-restore.sh [--visible <session:window>] all | sessions <name>..." >&2
    exit 2
    ;;
esac

plugins="$(tmux show-environment -g TMUX_PLUGIN_MANAGER_PATH 2>/dev/null || true)"
case "$plugins" in
  TMUX_PLUGIN_MANAGER_PATH=*) plugins="${plugins#TMUX_PLUGIN_MANAGER_PATH=}" ;;
  *) plugins="$HOME/.config/tmux/plugins/" ;;
esac
restore="${plugins%/}/tmux-resurrect/scripts/restore.sh"
if [[ ! -f "$restore" ]]; then
  echo "crash-restore: resurrect restore.sh not found at $restore (TMUX_PLUGIN_MANAGER_PATH=$plugins)" >&2
  echo "fix: install tmux-resurrect with tpm (prefix + I)" >&2
  exit 1
fi

# pick_snapshot DIR — basename of the snapshot to restore; empty when none is complete.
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

# keep_picked — filter TSV lines on stdin by session (field 2 for snapshot lines, the address
# prefix for mapping rows); passes everything for `all` and always keeps snapshot `state` lines.
keep_picked() {
  awk -F '\t' -v list="${picked[*]+${picked[*]}}" '
    BEGIN { n = split(list, a, " "); for (i = 1; i <= n; i++) want[a[i]] = 1 }
    {
      s = ($1 ~ /:/) ? substr($1, 1, index($1, ":") - 1) : $2
      if (n == 0 || $1 == "state" || s in want) print
    }'
}

dir="$(crash_dir)"
snap="$(pick_snapshot "$dir")"
if [[ -z "$snap" ]]; then
  echo "crash-restore: no snapshot to restore in $dir" >&2
  echo "fix: save first with prefix + C-s (scripts/crash-save.sh)" >&2
  exit 1
fi

# Restore is exclusive with saves: hold the real dir's save lock (wait for a running save), and a
# lock in $tmp so a save that reads @resurrect-dir during the swap skips instead of saving there.
until crash_lock "$dir"; do sleep 0.2; done
tmp="$(mktemp -d)"
crash_lock "$tmp"
real_dir="$(tmux show -gqv @resurrect-dir)"
never="$(tmux show -gqv @resurrect-never-overwrite)"
cleanup() {
  if [[ -n "$real_dir" ]]; then tmux set -g @resurrect-dir "$real_dir"; else tmux set -gu @resurrect-dir; fi
  if [[ -z "$never" ]]; then tmux set -gu @resurrect-never-overwrite; fi
  crash_unlock "$dir"
  rm -rf "${tmp:?}"
}
trap cleanup EXIT

keep_picked <"$dir/$snap" >"$tmp/$snap"
ln -s "$snap" "$tmp/last"
existing="$(tmux list-panes -a -F '#{session_name}:#{window_index}.#{pane_index}')"
tmux set -g @resurrect-dir "$tmp"
tmux set -g @resurrect-never-overwrite on
"$restore"
# resurrect moved the client to the saved active window; put it back (no client attached: nothing to do)
if [[ -n "$visible" ]]; then tmux switch-client -t "$visible" 2>/dev/null || true; fi

if [[ -f "$dir/$snap.pi" ]]; then
  while IFS=$'\t' read -r addr file cwd _; do
    # a pane that existed before restore keeps its process
    if printf '%s\n' "$existing" | grep -Fx -- "$addr" >/dev/null; then continue; fi
    tmux set -p -t "$addr" @pi_session "$file" \; set -p -t "$addr" @pi_cwd "$cwd" \; \
      set -p -t "$addr" @pi_pending 1
  done < <(keep_picked <"$dir/$snap.pi")
fi
"$HERE/crash-lazy.sh" run "$visible"
