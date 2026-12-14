#!/usr/bin/env bash
# tests/lib.sh — isolated-tmux test harness (sourced by tests/test_*.sh).
#
# Loads THIS worktree's *.conf into a throwaway tmux server, never the default one:
#   - copies <worktree>/*.conf into <tmp>/xdg/tmux and rewrites ~/.config/tmux to that root;
#   - <root>/scripts -> <worktree>/scripts (symlink);
#   - <root>/plugins holds symlinks to tpm, tmux-sensible, tmux-resurrect, tmux-continuum
#     from ~/.config/tmux/plugins (read-only);
#   - the server runs with HOME=<tmp>/home and XDG_CONFIG_HOME=<tmp>/xdg so tpm/sensible/continuum
#     resolve the temp config and nothing writes into the real home;
#   - a stub `pi` is first on PATH: it appends "<epoch_ms> <cwd> <args>" to $CRT_PI_LOG and sleeps;
#   - every config line naming crash-autosave.sh is dropped from the copies unless
#     CRT_CONFIG_AUTOSAVE=1 at crt_setup, so only tests that ask for it get the config-started
#     autosave loop (others start their own loop or none, and their saves stay deterministic).
#
# Usage (in a test):
#   HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
#   source "$HERE/lib.sh"
#   crt_setup                       # temp root + wrap.conf; sets CRT_TMP CRT_ROOT CRT_RESURRECT_DIR
#   crt_start                       # starts crtest-<tag>-<pid>-<n>, session "main"; sets CRT_SERVER
#   crt_tmux show -gv prefix        # tmux against CRT_SERVER
#   crt_attach                      # nested client in a crtest-outer-* server; crt_capture reads it
#   assert_eq "prefix" "C-e" "$(crt_tmux show -gv prefix)"
#   crt_finish                      # prints counts; exit 1 if any assertion failed
#
# Server names: crtest-<CRT_RUN_TAG>-<pid>-<n> and crtest-outer-<CRT_RUN_TAG>-<pid>-<n>;
# CRT_RUN_TAG defaults to "solo" (tests/run.sh exports its own). An EXIT trap kills only those
# servers and removes the temp dir.
# Platform: macOS (bash 3.2) and Linux; needs tmux and perl.

CRT_WORKTREE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CRT_LIVE_PLUGINS="${CRT_LIVE_PLUGINS:-$HOME/.config/tmux/plugins}"
CRT_RUN_TAG="${CRT_RUN_TAG:-solo}"
CRT_SERVERS=()
CRT_SERVER_N=0
CRT_PASS=0
CRT_FAIL=0
CRT_TMP=""
CRT_SERVER=""
CRT_OUTER=""
CRT_SOCKET_DIR="${TMUX_TMPDIR:-/tmp}/tmux-$(id -u)"

command -v tmux >/dev/null 2>&1 || { echo "tmux not found" >&2; exit 2; }
command -v perl >/dev/null 2>&1 || { echo "perl not found" >&2; exit 2; }

crt_cleanup() {
  local s
  for s in ${CRT_SERVERS[@]+"${CRT_SERVERS[@]}"}; do
    env -u TMUX tmux -L "$s" kill-server >/dev/null 2>&1 || true # already gone is fine
    # tmux leaves the socket file behind; keep it while the server lives so run.sh sees the leak
    if ! env -u TMUX tmux -L "$s" ls >/dev/null 2>&1; then rm -f "$CRT_SOCKET_DIR/$s"; fi
  done
  crt_kill_loops
  if [[ -n "$CRT_TMP" && -d "$CRT_TMP" ]]; then
    rm -rf "${CRT_TMP:?}"
  fi
}

# crt_kill_loops — kill crash-autosave.sh / crash-lazy.sh processes started from this test's root
# (and their children, e.g. the sleep they wait on). A loop started outside a tmux job (crash-lazy's
# detached pass) outlives kill-server by up to its sleep; this keeps it from outliving the test.
crt_kill_loops() {
  [[ -n "$CRT_TMP" ]] || return 0
  local pids p
  pids="$(ps -axo pid=,command= | NEEDLE="$CRT_TMP/" awk '
    index($0, ENVIRON["NEEDLE"]) && /crash-(autosave|lazy)\.sh/ { print $1 }')"
  for p in $pids; do
    pkill -TERM -P "$p" >/dev/null 2>&1 || true # no children is fine
    kill -TERM "$p" >/dev/null 2>&1 || true      # already exited is fine
  done
}
trap crt_cleanup EXIT

# crt_setup — build the temp root from the worktree config.
crt_setup() {
  CRT_TMP="$(mktemp -d "${TMPDIR:-/tmp}/crtest.XXXXXX")"
  CRT_TMP="$(cd "$CRT_TMP" && pwd -P)"
  CRT_HOME="$CRT_TMP/home"
  CRT_XDG="$CRT_TMP/xdg"
  CRT_ROOT="$CRT_XDG/tmux"
  CRT_RESURRECT_DIR="$CRT_TMP/resurrect"
  CRT_BIN="$CRT_TMP/bin"
  CRT_PI_LOG="$CRT_TMP/pi.log"
  mkdir -p "$CRT_HOME" "$CRT_ROOT/plugins" "$CRT_RESURRECT_DIR" "$CRT_BIN"
  : >"$CRT_HOME/.zshrc" # keeps zsh from running its new-user wizard
  : >"$CRT_PI_LOG"

  local f p
  for f in "$CRT_WORKTREE"/*.conf; do
    CRT_ROOT="$CRT_ROOT" CRT_KEEP_AUTOSAVE="${CRT_CONFIG_AUTOSAVE:-0}" perl -ne '
      next if $ENV{CRT_KEEP_AUTOSAVE} ne "1" && /crash-autosave\.sh/;
      s{~/\.config/tmux}{$ENV{CRT_ROOT}}g; print' "$f" >"$CRT_ROOT/$(basename "$f")"
  done
  ln -s "$CRT_WORKTREE/scripts" "$CRT_ROOT/scripts"
  for p in tpm tmux-sensible tmux-resurrect tmux-continuum; do
    [[ -d "$CRT_LIVE_PLUGINS/$p" ]] || { echo "missing plugin $CRT_LIVE_PLUGINS/$p" >&2; exit 2; }
    ln -s "$CRT_LIVE_PLUGINS/$p" "$CRT_ROOT/plugins/$p"
  done

  cat >"$CRT_TMP/wrap.conf" <<EOF
set -g @resurrect-dir '$CRT_RESURRECT_DIR'
set-environment -g TMUX_PLUGIN_MANAGER_PATH '$CRT_ROOT/plugins/'
source-file '$CRT_ROOT/tmux.conf'
EOF

  cat >"$CRT_BIN/pi" <<EOF
#!/usr/bin/env bash
ms="\$(perl -MTime::HiRes=time -e 'printf "%d", time*1000')"
printf '%s %s %s\n' "\$ms" "\$PWD" "\$*" >>'$CRT_PI_LOG'
exec sleep 100000
EOF
  chmod +x "$CRT_BIN/pi"
  export CRT_TMP CRT_HOME CRT_XDG CRT_ROOT CRT_RESURRECT_DIR CRT_BIN CRT_PI_LOG
}

# crt_start [session-name] — start a fresh isolated server with the temp config; sets CRT_SERVER.
crt_start() {
  local session="${1:-main}"
  CRT_SERVER_N=$((CRT_SERVER_N + 1))
  CRT_SERVER="crtest-$CRT_RUN_TAG-$$-$CRT_SERVER_N"
  CRT_SERVERS+=("$CRT_SERVER")
  env -u TMUX HOME="$CRT_HOME" XDG_CONFIG_HOME="$CRT_XDG" PATH="$CRT_BIN:$PATH" SHELL=/bin/zsh \
    tmux -L "$CRT_SERVER" -f "$CRT_TMP/wrap.conf" new-session -d -s "$session" -x 200 -y 50
}

# crt_tmux ARGS... — run tmux against the current isolated server.
crt_tmux() {
  env -u TMUX tmux -L "$CRT_SERVER" "$@"
}

# crt_attach [session] — attach a client to CRT_SERVER from inside an outer isolated server.
crt_attach() {
  local session="${1:-main}"
  CRT_OUTER="crtest-outer-$CRT_RUN_TAG-$$-$CRT_SERVER_N"
  CRT_SERVERS+=("$CRT_OUTER")
  env -u TMUX tmux -L "$CRT_OUTER" -f /dev/null new-session -d -x 200 -y 50 \
    "env -u TMUX tmux -L '$CRT_SERVER' attach -t '$session'"
  # shellcheck disable=SC2016 # expanded later by eval in crt_wait_for
  crt_wait_for "client attached" '[[ -n "$(crt_tmux list-clients 2>/dev/null)" ]]'
}

# crt_capture — print what the nested client shows.
crt_capture() {
  env -u TMUX tmux -L "$CRT_OUTER" capture-pane -p
}

# crt_wait_for DESC CONDITION [tries=50] — eval CONDITION every 0.1 s until true; false on timeout.
crt_wait_for() {
  local desc="$1" cond="$2" tries="${3:-50}" i=0
  while ((i < tries)); do
    if eval "$cond"; then return 0; fi
    sleep 0.1
    i=$((i + 1))
  done
  echo "timeout waiting for: $desc" >&2
  return 1
}

crt_ok() {
  CRT_PASS=$((CRT_PASS + 1))
  printf 'ok   %s\n' "$1"
}

crt_not_ok() {
  CRT_FAIL=$((CRT_FAIL + 1))
  printf 'FAIL %s\n' "$1"
}

# assert_eq NAME EXPECTED ACTUAL
assert_eq() {
  if [[ "$2" == "$3" ]]; then
    crt_ok "$1"
  else
    crt_not_ok "$1"
    printf '     expected: %s\n     actual:   %s\n' "$2" "$3"
  fi
}

# assert_contains NAME NEEDLE HAYSTACK
assert_contains() {
  if [[ "$3" == *"$2"* ]]; then
    crt_ok "$1"
  else
    crt_not_ok "$1"
    printf '     expected to contain: %s\n     actual: %s\n' "$2" "$3"
  fi
}

# crt_finish — print counts; exit 1 when any assertion failed.
crt_finish() {
  printf '%d passed, %d failed\n' "$CRT_PASS" "$CRT_FAIL"
  ((CRT_FAIL == 0))
}
