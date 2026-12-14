#!/usr/bin/env python3
"""Animate tmux window titles from the state pi agents report (pi extension `tmux-status`).

pi writes pane options @pi_state / @pi_since / @pi_done on its own pane. This one process per tmux
server reads them for every pane and writes:
  window option @pi_title  - the window name, animated for the most urgent pi pane in that window
  pane option   @pi_pane_title - the same for that pane alone (shown in pane borders, prefix P)
  global option @pi_summary - counts across all sessions for status-left

State -> animation (most urgent first; a window shows its most urgent pane):
  needs   heartbeat  question/permission/action waits for you; beats faster after 5 and 15 min
  error   neon       API error, or pi died and left its state behind (shell is back in the pane)
  done    breathe    finished while you looked elsewhere; slows and fades, gone after 15 min or a visit
  tool    scanline   running tools
  think   shimmer    model thinking/writing
  agents  wave       subagents/workflows running
  wait    dots       compaction, background jobs

Usage:
  ~/.config/tmux/scripts/pi-status.py               # started by tmux.conf (run-shell -b); one per server
  ~/.config/tmux/scripts/pi-status.py --self-test   # pure render/aggregation checks, no tmux
Requires: python3, tmux >= 3.2, truecolor terminal. Exits 0 when the tmux server goes away
or another instance already serves this server.
"""
import fcntl
import math
import os
import random
import subprocess
import sys
import time

FPS = 10
IDLE_TICK = 1.0  # seconds between polls while nothing animates
READ_EVERY = 0.5  # seconds between pane reads while animating
DONE_TTL = 15 * 60
SHELLS = {"zsh", "bash", "fish", "sh", "-zsh", "-bash", "login"}

# Lower = more urgent. A window shows its most urgent pane.
PRIORITY = {"needs": 0, "error": 1, "done": 2, "tool": 3, "think": 4, "agents": 5, "wait": 6}
SUMMARY = [("needs", "♥", "#ffb86c"), ("error", "✗", "#f7768e"), ("done", "✓", "#7dcfff")]
ACTIVE = {"tool", "think", "agents", "wait"}


def lerp(a, b, t):
    t = min(1.0, max(0.0, t))
    a, b = int(a[1:], 16), int(b[1:], 16)
    return "#%02x%02x%02x" % tuple(round(((a >> s) & 255) * (1 - t) + ((b >> s) & 255) * t) for s in (16, 8, 0))


def esc(text):
    return text.replace("#", "##")


def paint(cells):
    """[(char, colour, attrs)] -> tmux format; every cell resets attrs so styles never leak."""
    return "".join(f"#[fg={c},{a or 'nobold,nounderscore'}]{esc(ch)}" for ch, c, a in cells) + "#[default]"


def shimmer(w, t, age):
    p = (t % 1.8) / 1.8 * (len(w) + 6) - 3
    return paint([(ch, lerp("#5c6370", "#ffffff", 1 - abs(i - p) / 2.2), "") for i, ch in enumerate(w)])


def scanline(w, t, age):
    n = len(w)
    k = int(t * 8) % max(1, 2 * n - 2)
    k = k if k < n else 2 * n - 2 - k  # ping-pong
    return paint([(ch, "#e0af68", "bold,underscore") if i == k else (ch, "#6b7089", "") for i, ch in enumerate(w)])


def wave(w, t, age):
    return paint([(ch, lerp("#2e4a6e", "#9ad1ff", (1 + math.sin(t * 5 - i * 0.8)) / 2), "") for i, ch in enumerate(w)])


def dots(w, t, age):
    tail = ["   ", ".  ", ".. ", "..."][int(t * 3) % 4]
    return paint([(ch, "#c0caf5", "") for ch in w] + [(d, "#7aa2f7", "") for d in tail])


def heartbeat(w, t, age):
    period = 1.4 if age < 300 else 0.9 if age < 900 else 0.6  # louder the longer you are awaited
    x = (t % period) / period * 1.4
    b = max(math.exp(-((x - 0.05) / 0.06) ** 2), 0.8 * math.exp(-((x - 0.28) / 0.06) ** 2))
    return paint([(ch, lerp("#4c3a3a", "#ffb86c", b), "bold" if b > 0.5 else "") for ch in w])


def breathe(w, t, age):
    fade = min(1.0, age / DONE_TTL)  # 0 fresh .. 1 about to expire
    period = 2.4 + 3.6 * fade
    peak = lerp("#7dcfff", "#4b5263", fade)
    b = (1 - math.cos(t * 2 * math.pi / period)) / 2
    return paint([(ch, lerp("#3b4252", peak, b), "bold" if b > 0.75 and fade < 0.5 else "") for ch in w])


_flicker = {}


def neon(w, t, age, key=None):
    f = _flicker.setdefault(key, {"until": 0.0, "dim": False})
    if t > f["until"]:
        f["dim"] = random.random() < 0.18
        f["until"] = t + (random.uniform(0.04, 0.12) if f["dim"] else random.uniform(0.2, 1.2))
    return paint([(ch, "#3d5a4a", "") if f["dim"] else (ch, "#73f0b0", "bold") for ch in w])


STYLE = {"needs": heartbeat, "error": neon, "done": breathe, "tool": scanline, "think": shimmer, "agents": wave, "wait": dots}


def render(state, text, t, age, key):
    fn = STYLE[state]
    return fn(text, t, age, key) if fn is neon else fn(text, t, age)


def effective(p, now):
    """(state, since) a pane shows, or None; plus the tmux commands that clean up stale options."""
    state, done, cleanup = p["state"], p["done"], []
    target = ["-t", p["pane"]]
    if (state or done) and p["cmd"] in SHELLS:  # pi is gone but its state stayed: it crashed
        if p["visible"]:
            return None, [["set", "-pu", *target, o] for o in ("@pi_state", "@pi_since", "@pi_done")]
        return ("error", now), cleanup
    if state in PRIORITY:
        return (state, p["since"] or now), cleanup
    if done:
        if p["visible"] or now - done > DONE_TTL:
            return None, [["set", "-pu", *target, "@pi_done"]]
        return ("done", done), cleanup
    return None, cleanup


def summary(states):
    out = ""
    for st, glyph, colour in SUMMARY:
        n = sum(1 for s in states if s == st)
        if n:
            out += f" #[fg={colour}]{glyph}{n}"
    n = sum(1 for s in states if s in ACTIVE)
    if n:
        out += f" #[fg=#9ad1ff]~{n}"
    return out + "#[default]" if out else ""


FIELDS = ["pane_id", "window_id", "window_name", "pane_title", "pane_active", "window_active",
          "session_attached", "pane_current_command", "@pi_state", "@pi_since", "@pi_done"]


def read_panes():
    out = subprocess.run(["tmux", "list-panes", "-a", "-F", "\t".join("#{%s}" % f for f in FIELDS)],
                         capture_output=True, text=True)
    if out.returncode != 0:
        return None
    panes = []
    for line in out.stdout.splitlines():
        v = line.split("\t")
        if len(v) != len(FIELDS):
            continue  # a name with a tab in it; skip that pane rather than misread it
        num = lambda s: int(s) if s.isdigit() else 0
        panes.append({"pane": v[0], "window": v[1], "wname": v[2], "ptitle": v[3][:30],
                      "visible": v[4] == "1" and v[5] == "1" and v[6] not in ("", "0"),
                      "cmd": v[7], "state": v[8], "since": num(v[9]), "done": num(v[10])})
    return panes


def tmux_batch(cmds):
    if not cmds:
        return True
    args = []
    for c in cmds:
        args += [*c, ";"]
    return subprocess.run(["tmux", *args[:-1]], capture_output=True).returncode == 0


def single_instance():
    sock = (os.environ.get("TMUX") or "default").split(",")[0]
    path = f"/tmp/pi-status-{os.getuid()}-{sock.replace('/', '_')}.lock"
    fh = open(path, "w")
    try:
        fcntl.flock(fh, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        return None
    return fh  # keep the handle: the lock lives as long as this process


def main():
    lock = single_instance()
    if lock is None:
        return 0
    titled_windows, titled_panes, last_summary = set(), set(), None
    shown, last_read = {}, 0.0
    start = time.time()
    while True:
        now = time.time()
        if now - last_read >= READ_EVERY or not shown:
            panes = read_panes()
            if panes is None:
                return 0  # server gone
            last_read, cmds, shown = now, [], {}
            for p in panes:
                eff, clean = effective(p, int(now))
                cmds += clean
                if eff:
                    shown[p["pane"]] = (eff, p)
            tmux_batch(cmds)
        t = now - start
        cmds, windows, panes_now = [], {}, set()
        for pane, ((state, since), p) in shown.items():
            age = max(0, int(now) - since)
            cmds.append(["set", "-p", "-t", pane, "@pi_pane_title", render(state, p["ptitle"], t, age, pane)])
            panes_now.add(pane)
            best = windows.get(p["window"])
            if best is None or PRIORITY[state] < PRIORITY[best[0]]:
                windows[p["window"]] = (state, age, p["wname"])
        for wid, (state, age, name) in windows.items():
            cmds.append(["set", "-w", "-t", wid, "@pi_title", render(state, name, t, age, wid)])
        cmds += [["set", "-wu", "-t", w, "@pi_title"] for w in titled_windows - windows.keys()]
        cmds += [["set", "-pu", "-t", p, "@pi_pane_title"] for p in titled_panes - panes_now]
        s = summary([st for (st, _), _ in shown.values()])
        if s != last_summary:
            cmds.append(["set", "-g", "@pi_summary", s])
            last_summary = s
        tmux_batch(cmds)  # a pane/window closed meanwhile only fails its own command
        titled_windows, titled_panes = set(windows), panes_now
        time.sleep(1 / FPS if shown else IDLE_TICK)


def self_test():
    w = "pi"
    for st in STYLE:
        out = render(st, w, 1.23, 400, "k")
        assert out.endswith("#[default]") and out.count("#[fg=") >= len(w), (st, out)
    assert render("think", "a#b", 0, 0, "k").count("##") == 1  # '#' in names is escaped
    assert dots("ab", 0, 0).count("#[fg=") == 5  # fixed width: name + 3 dot cells
    base = {"pane": "%1", "visible": False, "cmd": "node", "state": "", "since": 0, "done": 0}
    assert effective(base, 1000) == (None, [])
    assert effective({**base, "state": "tool", "since": 900}, 1000) == (("tool", 900), [])
    assert effective({**base, "done": 950}, 1000) == (("done", 950), [])
    assert effective({**base, "done": 950, "visible": True}, 1000)[0] is None  # seen -> cleared
    assert effective({**base, "done": 1}, 1000 + DONE_TTL)[0] is None  # expired -> cleared
    assert effective({**base, "state": "think", "cmd": "zsh"}, 1000) == (("error", 1000), [])  # crashed
    assert len(effective({**base, "state": "think", "cmd": "zsh", "visible": True}, 1000)[1]) == 3
    assert summary(["needs", "think", "tool", "done"]) == " #[fg=#ffb86c]♥1 #[fg=#7dcfff]✓1 #[fg=#9ad1ff]~2#[default]"
    assert summary([]) == ""
    print("ok")
    return 0


if __name__ == "__main__":
    sys.exit(self_test() if sys.argv[1:] == ["--self-test"] else main())
