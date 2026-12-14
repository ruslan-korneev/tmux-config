#!/usr/bin/env bash
# Shared helpers for the crash-restore scripts: resurrect dir, last target, complete check, save lock.
# Sourced, never run. Talks to the tmux server named by $TMUX.
#
# Usage:
#   source "$HERE/crash-lib.sh"
#   dir="$(crash_dir)"; target="$(crash_last_target "$dir")"
#
# Platform: any, bash 3.2+.

# crash_dir — the resurrect dir: @resurrect-dir with ~/$HOME expanded, else resurrect's default.
crash_dir() {
  local d
  d="$(tmux show -gqv @resurrect-dir)"
  if [[ -z "$d" ]]; then
    if [[ -d "$HOME/.tmux/resurrect" ]]; then
      d="$HOME/.tmux/resurrect"
    else
      d="${XDG_DATA_HOME:-$HOME/.local/share}/tmux/resurrect"
    fi
  fi
  d="${d//\$HOME/$HOME}"
  printf '%s\n' "${d//\~/$HOME}"
}

# crash_last_target DIR — basename `last` points to; empty when there is no last.
crash_last_target() {
  if [[ -L "$1/last" ]]; then readlink "$1/last"; fi
}

# crash_complete FILE — true when the snapshot holds the final `state` line (resurrect writes it last).
crash_complete() {
  grep '^state' "$1" >/dev/null 2>&1
}

# crash_lock DIR — take the save lock (dir crash-save.lock, holder "PID START" in its `pid` file, START
# being the process start time); false when another save holds it. A stale lock is taken over: the
# holder pid is dead or now names a process with another start time (pid reused after a reboot), or the
# pid file is old-format (pid only) and older than 5 min, or there is no pid file and the lock is
# older than 5 min.
crash_lock() {
  local lock="$1/crash-save.lock"
  if ! mkdir "$lock" 2>/dev/null; then
    if crash_lock_held "$lock"; then return 1; fi
    rm -rf "$lock"
    mkdir "$lock" 2>/dev/null || return 1
  fi
  echo "$$ $(crash_proc_start "$$")" >"$lock/pid"
}

# crash_lock_held LOCK — true when the existing LOCK dir is not stale (rules at crash_lock).
crash_lock_held() {
  local lock="$1" pid="" start=""
  if [[ -f "$lock/pid" ]]; then read -r pid start <"$lock/pid" || true; fi
  if [[ -z "$pid" ]]; then
    [[ -z "$(find "$lock" -maxdepth 0 -mmin +5 2>/dev/null)" ]] # no pid file yet: a save just starting
    return
  fi
  if ! kill -0 "$pid" 2>/dev/null; then return 1; fi
  if [[ -n "$start" ]]; then
    [[ "$(crash_proc_start "$pid")" == "$start" ]]
    return
  fi
  [[ -z "$(find "$lock/pid" -mmin +5 2>/dev/null)" ]] # old-format pid file of a live, recent holder
}

# crash_proc_start PID — the process start time as ps prints it, whitespace squeezed; empty when gone.
crash_proc_start() {
  ps -o lstart= -p "$1" 2>/dev/null | awk '{ $1 = $1; print }'
}

crash_unlock() {
  rm -f "$1/crash-save.lock/pid"
  rmdir "$1/crash-save.lock"
}
