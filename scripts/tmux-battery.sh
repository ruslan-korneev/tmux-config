#!/bin/zsh
# Status-line segment: laptop battery + charge of each connected AirPods bud.
# Platform: macOS only (pmset, system_profiler). zsh, not bash 3.2: needs printf \U.
# Glyphs are Nerd Font Material Design icons, so the terminal font must be a Nerd Font.
#
# Usage:
#   ~/.config/tmux/scripts/tmux-battery.sh                     # prints tmux-styled text
#   set -ag status-right "#(~/.config/tmux/scripts/tmux-battery.sh)"   # in tmux.conf
#
# Exit codes: 0 — printed (possibly empty: no battery, no AirPods); 1 — missing tool.
set -euo pipefail

for tool in pmset system_profiler awk; do
  command -v "$tool" >/dev/null 2>&1 || { echo "tmux-battery: $tool not found" >&2; echo "fix: this script is macOS-only" >&2; exit 1; }
done

# Battery icon for 0..100; $2 = 1 when on power.
battery_icon() {
  local level=$(( $1 / 10 ))
  local -a plain=(f008e f007a f007b f007c f007d f007e f007f f0080 f0081 f0082 f0079)
  local -a charging=(f089f f089c f0086 f0087 f0088 f089d f0089 f089e f008a f008b f0085)
  if (( $2 )); then printf "\\U000${charging[level + 1]}"; else printf "\\U000${plain[level + 1]}"; fi
}

is_pct() { [[ $1 == <0-100> ]]; }  # external values: integer 0..100 only

# Hex, not named colours: wallust remaps the named palette (its "red" is dark blue). Catppuccin Mocha.
color_for() { if (( $1 <= 20 )); then echo '#f38ba8'; elif (( $1 <= 40 )); then echo '#f9e2af'; else echo '#a6e3a1'; fi; }
DIM='#7f849c'
POD='#cba6f7'


out=""

# Laptop
batt=$(pmset -g batt | grep -o '[0-9]*%; [a-zA-Z ]*' || true)  # no match = no internal battery
pct=${batt%%\%*}
if is_pct "$pct"; then
  plugged=1; [[ $batt == *discharging* ]] && plugged=0
  out+="#[fg=$(color_for $pct)]$(battery_icon $pct $plugged) ${pct}%"
fi

# AirPods: only devices listed under "Connected:" that report per-bud levels.
buds=$({ system_profiler SPBluetoothDataType 2>/dev/null || true; } | awk '
  /^ *Not Connected:/ { on = 0 } /^ *Connected:/ { on = 1 }
  on && /Left Battery Level:/  { gsub(/%/, "", $NF); l = $NF }
  on && /Right Battery Level:/ { gsub(/%/, "", $NF); r = $NF }
  END { print l, r }')
read -r left right <<< "$buds"
is_pct "$left" || left=""
is_pct "$right" || right=""
if [[ -n $left || -n $right ]]; then
  out+="  #[fg=$POD]$(printf '\uf025')"
  if [[ -n $left ]];  then out+=" #[fg=$DIM]L#[fg=$(color_for $left)]${left}%"; fi
  if [[ -n $right ]]; then out+=" #[fg=$DIM]R#[fg=$(color_for $right)]${right}%"; fi
fi

print -rn -- "$out"
