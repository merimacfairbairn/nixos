#!/usr/bin/python3 -I
"""hyprctl compatibility shim for running Opensky's Hyprland driver on sway.

Opensky 0.8.0 only drives Hyprland/X11/GNOME. Its Hyprland driver uses
`hyprctl` for geometry/pointer/focus and wlroots protocols (wtype, wlrctl, grim)
for everything else -- and sway implements those same wlroots protocols. This
shim answers the handful of hyprctl calls Opensky makes, using swaymsg.

Only the calls Opensky 0.8.0 makes are implemented:
  hyprctl -j monitors | -j cursorpos | -j activewindow
  hyprctl dispatch 'hl.dsp.cursor.move({ x = X, y = Y })'
  hyprctl dispatch 'hl.dsp.focus({ last = true })'
Anything else exits 1 so a new upstream call fails loudly instead of silently.

Limitation: sway has no IPC to READ the pointer position, so cursorpos returns
the last position this shim set (initially the output centre). Opensky's
"you moved the mouse, pause" detection therefore does not fire on sway; use the
stop keybinding (opensky --stop) instead.
"""
import json
import os
import re
import subprocess
import sys

STATE = os.path.join(os.environ.get("XDG_RUNTIME_DIR", "/tmp"), "opensky-sway")
CURSOR = os.path.join(STATE, "cursor.json")
TRANSFORMS = {"normal": 0, "90": 1, "180": 2, "270": 3, "flipped": 4,
              "flipped-90": 5, "flipped-180": 6, "flipped-270": 7}


def sway(*args):
    out = subprocess.run(["swaymsg", *args], capture_output=True, text=True, timeout=5)
    if out.returncode != 0:
        sys.stderr.write(out.stderr or out.stdout)
        sys.exit(1)
    return out.stdout


def outputs():
    """Active outputs. Opensky's Hyprland driver needs exactly one, so with
    several screens pick OPENSKY_SWAY_OUTPUT (e.g. DP-2), else the focused one."""
    act = [o for o in json.loads(sway("-r", "-t", "get_outputs")) if o.get("active")]
    want = os.environ.get("OPENSKY_SWAY_OUTPUT")
    if want:
        return [o for o in act if o["name"] == want] or act
    if len(act) > 1:
        return [o for o in act if o.get("focused")][:1] or act[:1]
    return act


def monitors():
    res = []
    for i, o in enumerate(outputs()):
        mode = o.get("current_mode") or {}
        r = o["rect"]
        scale = o.get("scale") or 1.0
        res.append({
            "id": i, "name": o["name"], "focused": bool(o.get("focused")),
            "x": r["x"], "y": r["y"],
            # Hyprland reports the physical mode; Opensky divides by scale.
            "width": mode.get("width") or round(r["width"] * scale),
            "height": mode.get("height") or round(r["height"] * scale),
            "scale": scale,
            "transform": TRANSFORMS.get(o.get("transform", "normal"), 0),
        })
    return res


def walk(node):
    yield node
    for c in node.get("nodes", []) + node.get("floating_nodes", []):
        yield from walk(c)


def tree():
    return json.loads(sway("-r", "-t", "get_tree"))


def focused_view(t):
    for n in walk(t):
        if n.get("focused") and n.get("type") in ("con", "floating_con") and n.get("pid"):
            return n
    return None


def cursorpos():
    try:
        with open(CURSOR) as f:
            c = json.load(f)
        return {"x": int(c["x"]), "y": int(c["y"])}
    except (OSError, ValueError, KeyError):
        o = outputs()[0]["rect"]
        return {"x": o["x"] + o["width"] // 2, "y": o["y"] + o["height"] // 2}


def save_cursor(x, y):
    os.makedirs(STATE, mode=0o700, exist_ok=True)
    tmp = CURSOR + ".tmp"
    with open(tmp, "w") as f:
        json.dump({"x": x, "y": y}, f)
    os.replace(tmp, CURSOR)


def is_opensky(n):
    props = n.get("window_properties") or {}
    return (props.get("class") or n.get("app_id") or "").lower() == "opensky" or \
        n.get("name") in ("Opensky", "Opensky Overlay")


def unhover_bar(t):
    """Make Electron forget that the bar is "active".

    When sway focuses a Wayland window, wlroots sets XWayland's input focus to
    PointerRoot, and Chromium's X11 backend then treats the X window under the
    pointer as focused. If the pointer is (or XWayland last saw it) over the bar,
    bar.isFocused() stays true and Opensky pauses every command with "Paused ·
    You took control". Moving the pointer across the bar and off it delivers the
    Enter/Leave pair that clears that state. The pointer ends where Opensky last
    put it, or just below the bar if that spot is on the bar. Only used after
    the bar itself had focus (the user clicked it), so the pointer is on it."""
    bars = [n for n in walk(t) if n.get("pid") and n.get("name") == "Opensky" and is_opensky(n)]
    if not bars:
        return
    r = bars[0]["rect"]
    cx, cy = r["x"] + r["width"] // 2, r["y"] + r["height"] // 2
    p = cursorpos()
    if r["x"] - 4 <= p["x"] <= r["x"] + r["width"] + 4 and r["y"] - 4 <= p["y"] <= r["y"] + r["height"] + 4:
        p = {"x": cx, "y": r["y"] + r["height"] + 60}
    import time
    time.sleep(0.1)   # let XWayland apply the focus change first
    sway("seat", "-", "cursor", "set", str(cx), str(cy))
    time.sleep(0.1)   # Enter on the bar ...
    sway("seat", "-", "cursor", "set", str(p["x"]), str(p["y"]))   # ... then Leave
    save_cursor(p["x"], p["y"])


def focus_last():
    """Give focus back from the Opensky bar to the window used before it.

    sway keeps per-container focus stacks ("focus": [ids, most recent first]);
    walk them from the focused workspace, skipping the branch that holds the
    currently focused view and any Opensky window. If an Opensky window doesn't
    have focus there is nothing to hand back (the bar is mapped with no_focus)
    and this does nothing: "last" would otherwise be the bar itself, and voice
    commands would pause with "You took control" (verified in the nested test).
    After handing focus back, unhover_bar() moves the pointer off the bar
    (EXPERIMENTAL: meant to stop the same pause after clicking the bar; not yet
    shown to be sufficient)."""
    t = tree()
    cur = focused_view(t)
    if cur is not None and is_opensky(cur):
        by_id = {n["id"]: n for n in walk(t)}
        parent = {}
        for n in walk(t):
            for c in n.get("nodes", []) + n.get("floating_nodes", []):
                parent[c["id"]] = n["id"]
        ws = cur["id"]
        while ws in parent and by_id[ws].get("type") != "workspace":
            ws = parent[ws]
        ancestors = set()
        a = cur["id"]
        while a in parent:
            ancestors.add(a)
            a = parent[a]

        def leaf(nid):
            n = by_id[nid]
            while n.get("focus"):
                n = by_id[n["focus"][0]]
            return n

        for cid in by_id[ws].get("focus", []):
            if cid in ancestors:
                continue
            target = leaf(cid)
            if target.get("pid") and target["id"] != cur["id"] and not is_opensky(target):
                sway(f"[con_id={target['id']}]", "focus")
                break
        unhover_bar(t)


def main(argv):
    if argv[:2] == ["-j", "monitors"]:
        print(json.dumps(monitors()))
    elif argv[:2] == ["-j", "cursorpos"]:
        print(json.dumps(cursorpos()))
    elif argv[:2] == ["-j", "activewindow"]:
        v = focused_view(tree())
        print(json.dumps({"address": hex(v["id"]) if v else "0x0",
                          "pid": v.get("pid") if v else 0,
                          "title": "", "class": ""}))
    elif len(argv) == 2 and argv[0] == "dispatch":
        expr = argv[1]
        m = re.fullmatch(r"hl\.dsp\.cursor\.move\(\{ x = (-?\d+), y = (-?\d+) \}\)", expr)
        if m:
            x, y = int(m.group(1)), int(m.group(2))
            sway("seat", "-", "cursor", "set", str(x), str(y))
            save_cursor(x, y)
        elif expr == "hl.dsp.focus({ last = true })":
            focus_last()
        else:
            sys.stderr.write("opensky sway shim: unsupported dispatch\n")
            return 1
        print("ok")
    else:
        sys.stderr.write("opensky sway shim: unsupported hyprctl call\n")
        return 1
    return 0


if __name__ == "__main__":
    if os.environ.get("OPENSKY_SHIM_DEBUG"):
        import io
        import time
        buf, real = io.StringIO(), sys.stdout
        sys.stdout = buf
        rc = main(sys.argv[1:])
        sys.stdout = real
        real.write(buf.getvalue())
        os.makedirs(STATE, mode=0o700, exist_ok=True)
        with open(os.path.join(STATE, "calls.log"), "a") as f:
            f.write("%.3f %s -> %s rc=%s\n" % (time.time(), sys.argv[1:], buf.getvalue().strip()[:200], rc))
        sys.exit(rc)
    sys.exit(main(sys.argv[1:]))
