#!/bin/zsh
# Status-line segment: laptop battery + charge of each connected AirPods bud and its case.
# Platform: macOS only (pmset, system_profiler).
#
# Usage:
#   ~/.config/tmux/scripts/tmux-battery.sh                     # prints tmux-styled text
#   set -g status-format[1] '#[align=right]#(~/.config/tmux/scripts/tmux-battery.sh)'   # in tmux.conf
#
# Exit codes: 0 — printed (possibly empty: no battery, no AirPods); 1 — missing tool.
set -euo pipefail

for tool in pmset system_profiler awk; do
  command -v "$tool" >/dev/null 2>&1 || { echo "tmux-battery: $tool not found" >&2; echo "fix: this script is macOS-only" >&2; exit 1; }
done

is_pct() { [[ $1 == <0-100> ]]; }  # external values: integer 0..100 only

# Hex, not named colours: wallust remaps the named palette (its "red" is dark blue). Catppuccin Mocha.
color_for() { if (( $1 <= 20 )); then echo '#f38ba8'; elif (( $1 <= 40 )); then echo '#f9e2af'; else echo '#a6e3a1'; fi; }
DIM='#7f849c'

out=""

# Laptop
batt=$(pmset -g batt | grep -o '[0-9]*%' || true)  # no match = no internal battery
pct=${batt%%\%*}
if is_pct "$pct"; then
  out+="#[fg=$(color_for $pct)]${pct}%"
fi

# AirPods: only devices listed under "Connected:" that report per-bud levels.
# Case level is reported only while a bud sits in the case; otherwise absent and C is hidden.
buds=$({ system_profiler SPBluetoothDataType 2>/dev/null || true; } | awk '
  BEGIN { l = r = c = "-" }  # placeholder keeps fields aligned for read when a level is absent
  /^ *Not Connected:/ { on = 0 } /^ *Connected:/ { on = 1 }
  on && /Left Battery Level:/  { gsub(/%/, "", $NF); l = $NF }
  on && /Right Battery Level:/ { gsub(/%/, "", $NF); r = $NF }
  on && /Case Battery Level:/  { gsub(/%/, "", $NF); c = $NF }
  END { print l, r, c }')
read -r left right case_pct <<< "$buds"
is_pct "$left" || left=""
is_pct "$right" || right=""
is_pct "$case_pct" || case_pct=""
if [[ -n $left ]];  then out+=" #[fg=$DIM]L#[fg=$(color_for $left)]${left}%"; fi
if [[ -n $right ]]; then out+=" #[fg=$DIM]R#[fg=$(color_for $right)]${right}%"; fi
if [[ -n $case_pct ]]; then out+=" #[fg=$DIM]C#[fg=$(color_for $case_pct)]${case_pct}%"; fi

print -rn -- "$out"
