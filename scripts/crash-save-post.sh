#!/usr/bin/env bash
# tmux-resurrect post-save-all hook — the only writer of the pi mapping. After every save it:
#   1. writes <resurrect-dir>/<last target>.pi atomically: one TSV row per pane with @pi_session,
#      session:window.pane, session file, cwd, name, @pi_turn (busy|idle);
#   2. prunes snapshots to the newest 50, never last's target or @crash-restore-candidate,
#      and deletes every .pi whose snapshot is gone;
#   3. sets @crash-saved-at to the current epoch.
#
# Usage:
#   set -g @resurrect-hook-post-save-all '~/.config/tmux/scripts/crash-save-post.sh'   # in a .conf
#
# Requires: tmux; talks to the server named by $TMUX (inherited from resurrect save.sh).
# Platform: any, bash 3.2+.
# Exit codes: 0 done; 1 a tmux or file operation failed.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/crash-lib.sh
source "$HERE/crash-lib.sh"

KEEP=50

# write_mapping DIR LAST — atomically rewrite DIR/LAST.pi with one TSV row per pane with @pi_session.
write_mapping() {
  local tmp t=$'\t'
  tmp="$(mktemp "$1/.pi.XXXXXX")"
  tmux list-panes -a -F \
    "#{session_name}:#{window_index}.#{pane_index}$t#{@pi_session}$t#{@pi_cwd}$t#{@pi_name}$t#{@pi_turn}" |
    awk -F '\t' '$2 != ""' >"$tmp"
  mv "$tmp" "$1/$2.pi"
}

# prune_snapshots DIR LAST CANDIDATE — keep the newest KEEP snapshots; LAST and CANDIDATE always
# stay and count inside KEEP.
prune_snapshots() {
  local dir="$1" last="$2" candidate="$3" kept=0 f name
  if [[ -n "$last" && -f "$dir/$last" ]]; then kept=$((kept + 1)); fi
  if [[ -n "$candidate" && "$candidate" != "$last" && -f "$dir/$candidate" ]]; then kept=$((kept + 1)); fi
  # newest first: the timestamp in the name sorts chronologically
  while IFS= read -r f; do
    name="${f##*/}"
    if [[ "$name" == "$last" || "$name" == "$candidate" ]]; then continue; fi
    if ((kept < KEEP)); then
      kept=$((kept + 1))
    else
      rm -f "$f"
    fi
  done < <(find "$dir" -maxdepth 1 -name 'tmux_resurrect_*.txt' | LC_ALL=C sort -r)
}

# remove_orphan_mappings DIR — delete every .pi whose snapshot is gone.
remove_orphan_mappings() {
  local pi
  for pi in "$1"/*.pi; do
    [[ -e "$pi" ]] || continue
    [[ -f "${pi%.pi}" ]] || rm -f "$pi"
  done
}

dir="$(crash_dir)"
last="$(crash_last_target "$dir")"

if [[ -n "$last" ]]; then write_mapping "$dir" "$last"; fi
candidate="$(tmux show -gqv @crash-restore-candidate)"
prune_snapshots "$dir" "$last" "${candidate##*/}"
remove_orphan_mappings "$dir"
tmux set -g @crash-saved-at "$(date +%s)"
