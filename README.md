# tmux-config

```
sudo apt-get update
sudo apt-get install tmux

# or if you're macos user
# `brew install tmux`
```

```bash
git clone git@github.com:ruslan-korneev/tmux-config.git ~/.config/tmux
git clone git@github.com:tmux-plugins/tpm.git ~/.config/tmux/plugins/tpm
```

```.tmux.conf
# ~/.tmux.conf
source-file ~/.config/tmux/tmux.conf
```

```bash
tmux new-session -s example
# <C-e>+I - this keybind will install plugins, just wait til something happen
# <C-e>+r - to reload config if you've changed it
```

## Crash restore

After a crash, reboot or `kill-server`, bring back the sessions, windows and the pi agents that ran in them.

- **Autosave**: `scripts/crash-autosave.sh` (started by `tmux-persistency.conf`, one loop per server) saves
  every `@crash-autosave-interval` seconds through tmux-resurrect. The post-save hook
  (`crash-save-post.sh`) also writes `<snapshot>.pi`, a map of panes to pi sessions, and keeps the 50 newest snapshots.
- **Status age**: the status-right shows `✓` while the last save is ≤ 10 min old (`crash-age.sh`); red `✗ Nm` when older, red `✗` when never saved.
- **Crash detection**: closing the last session writes `clean-exit` to the resurrect dir. A server that
  starts without it (crash, reboot, external `kill-server`) counts as an unplanned exit.
- **Restore screen**: after an unplanned exit, the first client that attaches gets a popup with the
  snapshot time, session count and agent count, and three choices:
  - `a` Restore all: every saved session; the window you are on stays in front.
  - `p` Pick: choose sessions with fzf.
  - `s` / `Esc` Skip: restore nothing.

  Restored pi panes start lazily: the visible window first, other windows when you visit them, the rest
  in the background `@crash-restore-stagger` seconds apart.

### Keys

- `prefix + C-s` (`C-e C-s`): save now (replaces resurrect's save).
- `prefix + C-r` (`C-e C-r`): open the restore screen (replaces resurrect's restore).

### Options

- `@crash-autosave-interval`: seconds between autosaves (default 60).
- `@crash-restore-stagger`: seconds between background pi starts (default 3).
- continuum `@continuum-boot` / `@continuum-restore` stay `off`: nothing is rebuilt at launch.

### Pane contract

The pi extension marks its panes with `@pi_session` (absolute session file), `@pi_cwd`, `@pi_name` and
`@pi_turn` (`busy`/`idle`); `@pi_state` belongs to the tmux-status extension and is never read. See `pi/docs/tmux-restore.md` in the agents repo (`~/.config/agents`).

### Tests

`bash tests/run.sh` runs shellcheck and every test on isolated tmux servers (never the default server).
