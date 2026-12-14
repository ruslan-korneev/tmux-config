#!/usr/bin/env python3
"""Animate tmux window titles from the state pi agents report (pi extension `tmux-status`).

pi writes pane options @pi_state / @pi_since / @pi_done on its own pane. This one process per tmux
server reads them for every pane and writes:
  window option @pi_title  - the window name, animated for the most urgent pi pane in that window
  pane option   @pi_pane_title - the same for that pane alone (shown in pane borders, prefix P)
  global option @pi_summary - counts across all sessions for status-left
  static labels for the session list (prefix s / prefix A), written only on change:
    pane @pi_eff (effective state, incl. done/crash) + @pi_pane_label, window @pi_win_label,
    session @pi_session_summary

State -> animation (most urgent first; a window shows its most urgent pane):
  needs   heartbeat  question/permission/action waits for you; beats faster after 5 and 15 min
  error   neon       API error, or pi died and left its state behind (shell is back in the pane)
  done    breathe    finished while you looked elsewhere; slows and fades, gone after 15 min or a visit
  tool    scanline   running tools
  think   shimmer    model thinking/writing
  agents  wave       subagents/workflows running
  wait    dots       compaction, background jobs

Sound: when a pane turns to "needs" while you are not looking at it, one soft sound plays
(afplay; at most one per BELL_COOLDOWN seconds, none for questions already pending at start).
Tune without editing: tmux set -g @pi_bell_volume 0.1  (0 = off), tmux set -g @pi_bell_sound <file>.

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
BELL_COOLDOWN = 60
BELL_SOUND = "/System/Library/Sounds/Tink.aiff"
BELL_VOLUME = "0.25"  # afplay -v: 1 = full; Alacritty's own bell (Funk, full volume) is not used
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


LABEL = {"needs": ("♥", "needs you", "#ffb86c"), "error": ("✗", "error", "#f7768e"), "done": ("✓", "done", "#7dcfff"),
         "tool": ("~", "tools", "#9ad1ff"), "think": ("~", "thinking", "#9ad1ff"),
         "agents": ("~", "subagents", "#9ad1ff"), "wait": ("~", "waiting", "#9ad1ff")}


def label(state):
    glyph, word, colour = LABEL[state]
    return f"#[fg={colour}]{glyph} {word}#[default]"


def labels(panes, shown):
    """{(scope flag, target, option): value} for every live target; "" = unset."""
    out, wins, sess = {}, {}, {}
    for p in panes:
        st = shown[p["pane"]][0][0] if p["pane"] in shown else None
        out[("-p", p["pane"], "@pi_eff")] = st or ""
        out[("-p", p["pane"], "@pi_pane_label")] = label(st) if st else ""
        best = wins.get(p["window"])
        wins[p["window"]] = st if st and (best is None or PRIORITY[st] < PRIORITY[best]) else best
        sess.setdefault(p["session"], []).append(st)
    for w, st in wins.items():
        out[("-w", w, "@pi_win_label")] = label(st) if st else ""
    for sid, sts in sess.items():
        out[("", sid, "@pi_session_summary")] = summary([x for x in sts if x])
    return out


def diff_cmds(old, new):
    """tmux commands turning `old` labels into `new`; targets gone since `old` are dropped, not unset."""
    cmds = []
    for (scope, target, opt), val in new.items():
        if old is not None and old.get((scope, target, opt), "") == val:
            continue
        if val:
            cmds.append(["set", *([scope] if scope else []), "-t", target, opt, val])
        else:
            cmds.append(["set", (scope or "-") + "u", "-t", target, opt])
    return cmds


FIELDS = ["session_id", "pane_id", "window_id", "window_name", "pane_title", "pane_active", "window_active",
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
        sid, v = v[0], v[1:]
        panes.append({"session": sid, "pane": v[0], "window": v[1], "wname": v[2], "ptitle": v[3][:30],
                      "visible": v[4] == "1" and v[5] == "1" and v[6] not in ("", "0"),
                      "cmd": v[7], "state": v[8], "since": num(v[9]), "done": num(v[10])})
    return panes


def new_asks(prev, needs):
    """Panes that just turned to needs and are not on screen. `needs`: {pane: visible}."""
    return {p for p, visible in needs.items() if p not in prev and not visible}


def ring():
    opt = lambda name: subprocess.run(["tmux", "show", "-gv", name], capture_output=True, text=True).stdout.strip()
    volume, sound = opt("@pi_bell_volume") or BELL_VOLUME, opt("@pi_bell_sound") or BELL_SOUND
    if volume.replace(".", "", 1).isdigit() and float(volume) > 0:
        subprocess.Popen(["afplay", "-v", volume, sound], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)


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
    shown, last_read, written, live = {}, 0.0, None, set()
    asking, last_bell = None, 0.0  # asking: panes in "needs" at the last read; None before the first read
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
            needs = {p["pane"]: p["visible"] for (st, _), p in shown.values() if st == "needs"}
            if asking is not None and new_asks(asking, needs) and now - last_bell >= BELL_COOLDOWN:
                ring()
                last_bell = now
            asking = set(needs)
            new = labels(panes, shown)
            # A failed command aborts the rest of tmux's command list, so after a failure rewrite everything.
            written = new if tmux_batch(cmds + diff_cmds(written, new)) else None
            live = {p["pane"] for p in panes} | {p["window"] for p in panes}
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
        # Unset only targets still alive: one dead target would abort the whole command list.
        cmds += [["set", "-wu", "-t", w, "@pi_title"] for w in (titled_windows - windows.keys()) & live]
        cmds += [["set", "-pu", "-t", p, "@pi_pane_title"] for p in (titled_panes - panes_now) & live]
        s = summary([st for (st, _), _ in shown.values()])
        if s != last_summary:
            cmds.append(["set", "-g", "@pi_summary", s])
            last_summary = s
        tmux_batch(cmds)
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
    a = {**base, "session": "$1", "window": "@1", "pane": "%1"}
    b = {**base, "session": "$1", "window": "@1", "pane": "%2"}
    lab = labels([a, b], {"%1": (("think", 0), a), "%2": (("needs", 0), b)})
    assert lab[("-w", "@1", "@pi_win_label")] == label("needs")  # window takes its most urgent pane
    assert lab[("-p", "%1", "@pi_eff")] == "think" and lab[("", "$1", "@pi_session_summary")].startswith(" #[fg=#ffb86c]♥1")
    assert diff_cmds(lab, lab) == []
    idle = labels([a, b], {})
    assert ["set", "-pu", "-t", "%2", "@pi_eff"] in diff_cmds(lab, idle)
    assert ["set", "-t", "$1", "@pi_session_summary", lab[("", "$1", "@pi_session_summary")]] in diff_cmds(idle, lab)
    assert ["set", "-u", "-t", "$1", "@pi_session_summary"] in diff_cmds(lab, idle)
    assert diff_cmds(lab, labels([a], {})) == diff_cmds(lab, {k: v for k, v in idle.items() if "%2" not in k})  # gone: dropped
    assert new_asks({"%1"}, {"%1": False, "%2": False, "%3": True}) == {"%2"}  # old ask and on-screen pane: no sound
    print("ok")
    return 0


if __name__ == "__main__":
    sys.exit(self_test() if sys.argv[1:] == ["--self-test"] else main())
