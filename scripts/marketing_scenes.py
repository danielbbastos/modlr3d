#!/usr/bin/env python3
"""Stage the App Store screenshot scenes in a live DEBUG app over the bridge.

Each scene builds its model through /v1/exec (the same DocumentCommands a
person's taps record), colours it with `body.setMaterial`, hides the
construction sketches with `item.setHidden`, and frames it. The touch-only
parts of a shot — a Dimension tool pass, an armed Extrude, an open History
panel or Export menu — are done by hand on top; see the shot list in
docs/APP_STORE_READINESS.md.

Launch each scene in its own titled design, e.g.

    SIMCTL_CHILD_M3D_AGENT=1 SIMCTL_CHILD_M3D_AGENT_PORT=8899 \
    SIMCTL_CHILD_M3D_FRESH=1 SIMCTL_CHILD_M3D_FRESH_NAME="Mounting Plate" \
      xcrun simctl launch <udid> pt.tachyon.modlr
    M3D_PORT=8899 python3 scripts/marketing_scenes.py plate

Scenes: plate (sketch / extrude / history). World is Y-up; the ground
sketch plane is XZ. (Very small parts tessellate too coarsely to show;
scaling them up does not help.)
"""

import json, os, subprocess, sys, time, urllib.error, urllib.request

PORT = os.environ.get("M3D_PORT", "8899")
BASE = f"http://127.0.0.1:{PORT}"
HERE = os.path.dirname(os.path.abspath(__file__))


def call(path, payload=None):
    data = json.dumps(payload).encode() if payload is not None else None
    req = urllib.request.Request(BASE + path, data=data, headers={"Content-Type": "application/json"})
    try:
        with urllib.request.urlopen(req, timeout=300) as r:
            return json.load(r)
    except urllib.error.HTTPError as e:
        return json.load(e)


def X(op, args):
    r = call("/v1/exec", {"op": op, "args": args})
    if not r.get("ok") or r.get("evalErrors"):
        sys.exit(f"{op} failed: {json.dumps(r)[:600]}")
    return r


def bodies():
    return call("/v1/state")["bodies"]


def paint(ids, **material):
    X("body.setMaterial", {"bodyIDs": list(ids), **material})


def view(*ids):
    # Standard views animate; back-to-back camera commands cancel each other.
    for i in ids:
        call("/v1/command", {"id": i})
        time.sleep(1.2)


def rebuild(script):
    env = dict(os.environ, M3D_PORT=PORT)
    out = subprocess.run([sys.executable, os.path.join(HERE, script)], env=env,
                         capture_output=True, text=True)
    if out.returncode != 0:
        sys.exit(f"{script} failed:\n{out.stdout[-1500:]}{out.stderr[-1500:]}")


def finish():
    X("item.setHidden", {"allSketches": True})
    view("view.isometric", "view.fit")
    for b in bodies():
        print(f"  {b['name']:<12} {b['id']}  {b['volumeMM3']:,.0f} mm3  brep={b['brep']}")


# ---- plate: the Mac listing's mounting plate -----------------------------------

def plate():
    sk = X("sketch.create", {"name": "Plate"})["sketchID"]
    X("sketch.addEntities", {"sketchID": sk, "entities": [
        {"kind": "rect", "min": [-20, -12], "max": [20, 12]},
        {"kind": "circle", "center": [-12, 0], "radius": 3},
        {"kind": "circle", "center": [12, 0], "radius": 3}]})
    body = X("feature.extrude", {"sketchID": sk, "seedPoint": [0, 8], "distance": 6})["producedBodyIDs"][0]
    edges = call(f"/v1/edges?body={body}")["edges"]
    corners = [e["index"] for e in edges
               if e.get("midpoint") and abs(e["midpoint"][1] - 3) < 0.1 and abs(e["lengthMM"] - 6) < 0.1]
    X("feature.fillet", {"bodyID": body, "radius": 4, "edges": corners})
    edges = call(f"/v1/edges?body={body}")["edges"]
    # Every edge of the top face: 4 lines, 4 corner arcs, 2 hole rims. (A
    # `convex` filter dropped one hole rim and left it sharp.)
    top = [e["index"] for e in edges
           if e.get("midpoint") and abs(e["midpoint"][1] - 6) < 0.1]
    X("feature.fillet", {"bodyID": body, "radius": 1, "edges": top})
    boss = X("sketch.create", {"name": "Boss", "origin": [0, 6, 0]})["sketchID"]
    X("sketch.addEntities", {"sketchID": boss, "entities": [
        {"kind": "circle", "center": [0, 0], "radius": 5}]})
    X("feature.extrude", {"sketchID": boss, "seedPoint": [0, 0], "distance": 4.5,
                          "boolean": "union", "booleanTargets": [body]})
    paint([body], color=[0.30, 0.56, 0.96], roughness=0.3)
    finish()


if __name__ == "__main__":
    scenes = {"plate": plate}
    if len(sys.argv) != 2 or sys.argv[1] not in scenes:
        sys.exit(f"usage: marketing_scenes.py {'|'.join(scenes)}")
    scenes[sys.argv[1]]()
