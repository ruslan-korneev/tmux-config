#!/bin/bash
# Notes session (obsi.nvim): window "todo" with today's todos, window "daily"
# with today's daily note. Reuses whatever is alive, recreates what is missing.
PATH="$PATH:/opt/homebrew/bin"
VAULT="$HOME/obsidian/vaults/home"

ensure_window() { # name, command
  if ! tmux has-session -t notes 2>/dev/null; then
    tmux new-session -d -s notes -n "$1" -c "$VAULT" "$2"
  elif ! tmux list-windows -t notes -F '#W' | grep -qx "$1"; then
    tmux new-window -d -t notes -n "$1" -c "$VAULT" "$2"
  fi
}

ensure_window todo "nvim +ObsiTodoToday"
ensure_window daily "nvim +ObsiDaily"
tmux select-window -t notes:todo
# The popup must close when notes dies, not hop to another session (global detach-on-destroy is off).
tmux set-option -t notes detach-on-destroy on

# Called from the popup with TMUX unset: attach a nested client to "notes".
if [ -n "$TMUX" ]; then
  tmux switch-client -t notes
else
  exec tmux attach-session -t notes
fi
