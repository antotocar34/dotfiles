"""List Rex sessions as rex.ui.pick items whose id is a precise reference to paste into a prompt.

  rex-session-ref --local      this host's Rex sessions, one item per tab/pane (JSON list)
  rex-session-ref --list       local items + worker-bee items from a cache, then refreshes that
                               cache in the background (so the picker never waits on ssh)
  rex-session-ref --refresh    refresh the worker-bee cache now

A reference looks like
  [rex@worker-bee novelty-label-stability › Principal | copilot <uuid> | ~/work/novelty_effect]
"""
import glob
import json
import os
import subprocess
import sys
import time
from concurrent.futures import ThreadPoolExecutor

HOME = os.path.expanduser("~")
STATE = os.path.join(HOME, ".copilot", "session-state")
CACHE = os.path.join(HOME, ".cache", "rex-session-ref", "worker-bee.json")
REX = os.environ.get("REX_BIN", "rex")


def rexj(*args):
    r = subprocess.run([REX, "--autostart=false", "--timeout", "3s", *args], capture_output=True, text=True)
    try:
        return json.loads(r.stdout) if r.returncode == 0 else {}
    except json.JSONDecodeError:
        return {}


def short(p):
    return p.replace(HOME, "~", 1) if p and p.startswith(HOME) else (p or "")


def copilot_by_pid():
    """pid (and its parent/grandparent, e.g. a bash wrapper Rex sees as owner) -> copilot session id."""
    locks = {}
    for f in glob.glob(os.path.join(STATE, "*", "inuse.*.lock")):
        try:
            pid = int(f.rsplit(".", 2)[-2])
            os.kill(pid, 0)
        except (ValueError, ProcessLookupError, PermissionError):
            continue
        locks[pid] = os.path.basename(os.path.dirname(f))
    out = dict(locks)
    if locks:
        ps = subprocess.run(["ps", "-A", "-o", "pid=,ppid="], capture_output=True, text=True).stdout
        parent = {}
        for line in ps.splitlines():
            a = line.split()
            if len(a) == 2:
                parent[int(a[0])] = int(a[1])
        for pid, sid in locks.items():
            p = pid
            for _ in range(3):
                p = parent.get(p, 1)
                if p <= 1:
                    break
                out.setdefault(p, sid)
    return out


def workspace(cid):
    try:
        t = open(os.path.join(STATE, cid, "workspace.yaml")).read()
    except OSError:
        return {}
    d = {}
    for line in t.splitlines():
        k, _, v = line.partition(": ")
        if k in ("cwd", "name", "summary"):
            d[k] = v.strip().strip("'\"")
    return d


def local_items(host):
    me = os.environ.get("REX_BLOCK")
    by_pid = copilot_by_pid()
    items = []
    tag = "rex" if host == "laptop" else "rex@" + host
    sessions = rexj("ls", "--json").get("sessions", [])
    with ThreadPoolExecutor(16) as ex:
        wins = list(ex.map(lambda s: rexj("window", "ls", "-s", s["session_id"], "--json").get("windows", []), sessions))
        blocks = []
        for s, ws in zip(sessions, wins):
            for w in ws:
                wlabel = w.get("label") or ""
                wlabel = "" if wlabel.startswith("Window ") else wlabel
                for layer in w.get("layers", []):
                    for b in layer.get("blocks", []):
                        if b["block_id"] != me:
                            blocks.append((s["session_id"], wlabel, b))

        def probe(x):
            sid, wlabel, b = x
            bid = b["block_id"]
            st = (rexj("block", "call", "-s", sid, "-b", bid, "program_status", "{}").get("records") or [{}])[0]
            title = rexj("block", "call", "-s", sid, "-b", bid, "title", "{}").get("title", "")
            title = title.replace(" - GitHub Copilot", "").replace(" - Waiting for background agents", "")
            return dict(sid=sid, bid=bid, wlabel=wlabel, blabel=b.get("label") or "", app=st.get("app"),
                        state=st.get("state"), title=title, cid=by_pid.get((st.get("owner") or {}).get("pid")))

        probed = list(ex.map(probe, blocks))
    for s in sessions:
        sid, label = s["session_id"], s.get("label") or s["session_id"]
        rows = [r for r in probed if r["sid"] == sid]
        if not rows:
            continue
        blank = lambda r: not (r["cid"] or r["app"] or r["title"])
        rows = [r for r in rows if not blank(r) or not any(o is not r and o["wlabel"] == r["wlabel"] and not blank(o)
                                                            for o in rows)]
        for r in rows:
            ws = workspace(r["cid"]) if r["cid"] else {}
            tab = r["wlabel"] or r["title"] or r["blabel"]
            name = label + (" › " + tab if tab and tab != label else "")
            ref = [tag + " " + name]
            if r["cid"]:
                ref.append("copilot " + r["cid"])
            else:
                ref.append(r["bid"])
            if ws.get("cwd"):
                ref.append(short(ws["cwd"]))
            sub = [x for x in (r["title"] if r["title"] != tab else "", r["app"] or "shell", r["state"] or "",
                               short(ws.get("cwd", ""))) if x]
            items.append(dict(id="[" + " | ".join(ref) + "]", title=name, subtitle=" · ".join(sub),
                              icon="terminal", detail=host))
    return items


def refresh():
    env = dict(os.environ, WB_NO_WAKE="1")
    try:
        r = subprocess.run(["ssh", "-o", "BatchMode=yes", "-o", "ConnectTimeout=5", "worker-bee",
                            "rex-session-ref --local worker-bee"], capture_output=True, text=True, timeout=30, env=env)
        items = json.loads(r.stdout)
    except (subprocess.TimeoutExpired, json.JSONDecodeError, OSError):
        return False
    os.makedirs(os.path.dirname(CACHE), exist_ok=True)
    tmp = CACHE + ".tmp"
    json.dump(dict(t=time.time(), items=items), open(tmp, "w"))
    os.replace(tmp, CACHE)
    return True


def main():
    mode = sys.argv[1] if len(sys.argv) > 1 else "--list"
    if mode == "--local":
        json.dump(local_items(sys.argv[2] if len(sys.argv) > 2 else "laptop"), sys.stdout)
    elif mode == "--refresh":
        sys.exit(0 if refresh() else 1)
    elif mode == "--list":
        items = local_items("laptop")
        try:
            c = json.load(open(CACHE))
            mins = int((time.time() - c["t"]) / 60)
            for it in c["items"]:
                it["detail"] = "worker-bee" + (" (%dm ago)" % mins if mins >= 2 else "")
            items += c["items"]
        except (OSError, ValueError, KeyError):
            pass
        json.dump(items, sys.stdout)
        sys.stdout.flush()
        subprocess.Popen([sys.executable, os.path.abspath(__file__), "--refresh"], start_new_session=True,
                         stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    else:
        sys.exit(__doc__)


if __name__ == "__main__":
    main()
