#!/usr/bin/env bash
# tests/run.sh — the repo's full check: shellcheck + every tests/test_*.sh in isolated tmux servers.
#
# Usage:
#   bash tests/run.sh                         # shellcheck + all tests/test_*.sh
#   bash tests/run.sh tests/test_baseline.sh  # shellcheck + only the given test files
#   CRT_SKIP_SHELLCHECK=1 bash tests/run.sh t.sh  # tests only (used by test_baseline's self-test)
#
# Shellcheck covers every bash script under scripts/ and tests/; any other shebang (zsh, python,
# e.g. scripts/tmux-battery.sh, scripts/pi-status.py) is skipped. Each test runs with CRT_RUN_TAG=r<pid>, so its servers are
# crtest-r<pid>-* / crtest-outer-r<pid>-*; after the tests any such server still alive is killed and reported as a leak.
# The default tmux server is only read (`tmux ls` before/after) and must list the same sessions.
# Prerequisites: tmux, shellcheck, perl; plugins in ~/.config/tmux/plugins (tests/lib.sh).
# Exit codes: 0 all passed; 1 a test, shellcheck, leak or default-server check failed.

set -uo pipefail # no -e: aggregates many checks into one verdict

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$HERE/.." && pwd)"
command -v shellcheck >/dev/null 2>&1 || { echo "shellcheck not found" >&2; echo "brew install shellcheck" >&2; exit 1; }

export CRT_RUN_TAG="r$$"
socket_dir="${TMUX_TMPDIR:-/tmp}/tmux-$(id -u)"
fail=0
passed=0
failed_names=()

default_before="$(env -u TMUX tmux ls -F "#{session_name}" 2>&1)"

sc_files=()
if [[ "${CRT_SKIP_SHELLCHECK:-0}" != 1 ]]; then
  echo "==> shellcheck"
  for f in "$REPO"/scripts/* "$REPO"/tests/*.sh; do
    [[ -f "$f" ]] || continue
    if ! head -n 1 "$f" | grep 'bash' >/dev/null; then
      echo "skip (not bash): ${f#"$REPO"/}"
      continue
    fi
    sc_files+=("$f")
  done
  if ((${#sc_files[@]})); then
    if shellcheck -x -s bash "${sc_files[@]}"; then
      echo "ok   shellcheck (${#sc_files[@]} files)"
    else
      echo "FAIL shellcheck"
      fail=1
    fi
  fi
fi

tests=("$@")
if ((${#tests[@]} == 0)); then
  for f in "$HERE"/test_*.sh; do
    [[ -f "$f" ]] && tests+=("$f")
  done
fi

for t in ${tests[@]+"${tests[@]}"}; do
  name="$(basename "$t" .sh)"
  echo "==> $name"
  if bash "$t"; then
    passed=$((passed + 1))
  else
    echo "FAIL $name"
    failed_names+=("$name")
    fail=1
  fi
done

leaks=()
for s in "$socket_dir/crtest-$CRT_RUN_TAG-"* "$socket_dir/crtest-outer-$CRT_RUN_TAG-"*; do
  [[ -e "$s" ]] || continue
  name="$(basename "$s")"
  if env -u TMUX tmux -L "$name" ls >/dev/null 2>&1; then
    leaks+=("$name")
    env -u TMUX tmux -L "$name" kill-server >/dev/null 2>&1 || true # best effort; reported below
  fi
  rm -f "$s"
done
if ((${#leaks[@]})); then
  echo "FAIL leaked servers: ${leaks[*]}"
  fail=1
fi

default_after="$(env -u TMUX tmux ls -F "#{session_name}" 2>&1)"
if [[ "$default_before" != "$default_after" ]]; then
  echo "FAIL default tmux server changed"
  printf 'before:\n%s\nafter:\n%s\n' "$default_before" "$default_after"
  fail=1
fi

echo "---"
echo "${passed} passed, ${#failed_names[@]} failed"
if ((${#failed_names[@]})); then
  echo "failed: ${failed_names[*]}"
fi
exit "$fail"
