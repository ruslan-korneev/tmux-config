#!/usr/bin/env bash
# tests/test_baseline.sh — pins TODAY's config behaviour that the crash-restore work must keep:
# prefix, the r/s/S/R prefix bindings, core options, status bar lines, continuum boot/restore off,
# no restore at launch even with a saved snapshot (commit 1901150), and the tests/run.sh contract
# (exit code, failing name, pass count, no leaked crtest-* servers).
# Not covered: other key bindings, plugins outside tpm/sensible/resurrect/continuum, visuals.
#
# Usage: bash tests/test_baseline.sh
# Exit codes: 0 all assertions passed; 1 any failed; 2 missing prerequisite.

set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=tests/lib.sh
source "$HERE/lib.sh"

crt_setup
crt_start

# --- prefix and bindings --------------------------------------------------------------------
assert_eq "prefix is C-e" "C-e" "$(crt_tmux show -gv prefix)"

assert_eq "prefix r reloads tmux.conf with a message" \
  "bind-key -T prefix r source-file $CRT_ROOT/tmux.conf \\; display-message \"Tmux config reloaded!\"" \
  "$(crt_tmux list-keys -T prefix r)"
# `choose-session` is stored by tmux as its alias `choose-tree -s`.
assert_eq "prefix s is choose-session" \
  'bind-key -T prefix s choose-tree -s -F "#{E:@pi_tree_format}"' \
  "$(crt_tmux list-keys -T prefix s)"
assert_eq "prefix S renames the session" \
  'bind-key -T prefix S command-prompt "rename-session %%"' \
  "$(crt_tmux list-keys -T prefix S)"
assert_eq "prefix R is tmux-sensible's reload" \
  "bind-key -T prefix R run-shell \" \\t\\t\\ttmux source-file $CRT_ROOT/tmux.conf > /dev/null; \\t\\t\\ttmux display-message 'Sourced $CRT_ROOT/tmux.conf!'\"" \
  "$(crt_tmux list-keys -T prefix R)"

# --- core options and status bar ------------------------------------------------------------
assert_eq "escape-time 0" "0" "$(crt_tmux show -gv escape-time)"
assert_eq "history-limit 1000000" "1000000" "$(crt_tmux show -gv history-limit)"
assert_eq "base-index 1" "1" "$(crt_tmux show -gv base-index)"
assert_eq "mode-keys vi" "vi" "$(crt_tmux show -wgv mode-keys)"
assert_eq "status 2" "2" "$(crt_tmux show -gv status)"
assert_eq "status-position top" "top" "$(crt_tmux show -gv status-position)"
assert_eq "extended-keys on" "on" "$(crt_tmux show -gv extended-keys)"
assert_contains "status-format[1] runs tmux-battery.sh" "scripts/tmux-battery.sh" \
  "$(crt_tmux show -gv 'status-format[1]')"
assert_contains "status-right shows time and date" '#[fg=cyan]%H:%M #[fg=yellow]%Y-%m-%d' \
  "$(crt_tmux show -gv status-right)"

# --- continuum ------------------------------------------------------------------------------
assert_eq "@continuum-boot off" "off" "$(crt_tmux show -gv @continuum-boot)"
assert_eq "@continuum-restore off" "off" "$(crt_tmux show -gv @continuum-restore)"

# --- no restore at launch -------------------------------------------------------------------
# Real resurrect save of 2 sessions (alpha: 2 windows, beta: 1) into the temp resurrect dir.
crt_tmux rename-session -t main alpha
crt_tmux new-window -t alpha
crt_tmux new-session -d -s beta
save_script="$(crt_tmux show -gv @resurrect-save-script-path)"
crt_tmux run-shell "$save_script quiet"
snapshot="$CRT_RESURRECT_DIR/last"
assert_contains "precondition: snapshot is complete and holds 2 sessions" \
  "alpha beta state" \
  "$(awk -F'\t' '$1=="window"{s[$2]=1} $1=="state"{st=1} END{printf "%s%s%s", (s["alpha"]?"alpha ":""), (s["beta"]?"beta ":""), (st?"state":"")}' "$snapshot")"
crt_tmux kill-server

crt_start fresh
sleep 5
assert_eq "fresh server keeps only its starting session with 1 window" \
  "fresh 1" \
  "$(crt_tmux list-sessions -F '#{session_name} #{session_windows}')"

# --- run.sh contract ------------------------------------------------------------------------
fake="$CRT_TMP/fake"
mkdir -p "$fake"
cat >"$fake/test_fake_pass.sh" <<EOF
set -euo pipefail
source '$HERE/lib.sh'
crt_setup; crt_start
echo "\$CRT_SERVER" >>'$fake/servers'
assert_eq "fake pass" "C-e" "\$(crt_tmux show -gv prefix)"
crt_finish
EOF
cat >"$fake/test_fake_fail.sh" <<EOF
set -euo pipefail
source '$HERE/lib.sh'
crt_setup; crt_start
echo "\$CRT_SERVER" >>'$fake/servers'
assert_eq "fake fail" "C-b" "\$(crt_tmux show -gv prefix)"
crt_finish
EOF
cat >"$fake/test_fake_leak.sh" <<EOF
set -euo pipefail
source '$HERE/lib.sh'
crt_setup; crt_start
echo "\$CRT_SERVER" >>'$fake/servers'
trap - EXIT # simulates a test that dies without cleanup
EOF

default_before="$(env -u TMUX tmux ls -F '#{session_name}' 2>&1 || true)"

rc=0
out="$(CRT_SKIP_SHELLCHECK=1 bash "$HERE/run.sh" "$fake/test_fake_pass.sh" "$fake/test_fake_pass.sh" 2>&1)" || rc=$?
assert_eq "run.sh exits 0 when all tests pass" "0" "$rc"
assert_contains "run.sh prints the pass count" "2 passed, 0 failed" "$out"

rc=0
out="$(CRT_SKIP_SHELLCHECK=1 bash "$HERE/run.sh" "$fake/test_fake_pass.sh" "$fake/test_fake_fail.sh" 2>&1)" || rc=$?
assert_eq "run.sh exits 1 when a test fails" "1" "$rc"
assert_contains "run.sh names the failing test" "failed: test_fake_fail" "$out"

rc=0
out="$(CRT_SKIP_SHELLCHECK=1 bash "$HERE/run.sh" "$fake/test_fake_leak.sh" 2>&1)" || rc=$?
assert_eq "run.sh exits 1 when a test leaks a server" "1" "$rc"
assert_contains "run.sh reports the leaked server" "FAIL leaked servers: crtest-" "$out"

alive=""
while IFS= read -r s; do
  if env -u TMUX tmux -L "$s" ls >/dev/null 2>&1; then alive="$alive $s"; fi
done <"$fake/servers"
assert_eq "every crtest server the runs started is gone" "" "$alive"
assert_eq "default server lists the same sessions" "$default_before" \
  "$(env -u TMUX tmux ls -F '#{session_name}' 2>&1 || true)"

crt_finish
