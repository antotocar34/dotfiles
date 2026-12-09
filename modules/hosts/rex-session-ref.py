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
import re
import shutil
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


def process_table():
    """pid -> (ppid, args) for every process."""
    ps = subprocess.run(["ps", "-A", "-o", "pid=,ppid=,args="], capture_output=True, text=True).stdout
    out = {}
    for line in ps.splitlines():
        a = line.split(None, 2)
        if len(a) >= 2 and a[0].isdigit() and a[1].isdigit():
            out[int(a[0])] = (int(a[1]), a[2] if len(a) > 2 else "")
    return out


def copilot_by_pid(procs):
    """(pid -> copilot session id, live session ids -> pid). A pid also maps its parent/grandparent
    (e.g. a bash wrapper or tmux pane shell). A process hosting several sessions (a Principal plus the
    Orchestrator it created in-process) maps to the session that wasn't created by another one."""
    live = {}
    for f in glob.glob(os.path.join(STATE, "*", "inuse.*.lock")):
        try:
            pid = int(f.rsplit(".", 2)[-2])
            os.kill(pid, 0)
        except (ValueError, ProcessLookupError, PermissionError):
            continue
        live[os.path.basename(os.path.dirname(f))] = pid
    locks = {}
    for cid, pid in sorted(live.items(), key=lambda kv: bool(workspace(kv[0]).get("created_by_session_id"))):
        locks.setdefault(pid, cid)
    out = dict(locks)
    for pid, sid in locks.items():
        p = pid
        for _ in range(3):
            p = procs.get(p, (1, ""))[0]
            if p <= 1:
                break
            out.setdefault(p, sid)
    return out, live


def tmux_panes():
    """tmux session name -> [pane pids], over every tmux server socket of this user."""
    tmux = shutil.which("tmux") or next((t for t in (HOME + "/.nix-profile/bin/tmux", "/opt/homebrew/bin/tmux")
                                         if os.path.exists(t)), None)
    out = {}
    if not tmux:
        return out
    tmpdir = os.environ.get("TMUX_TMPDIR", "/tmp")
    for sock in glob.glob(os.path.join(tmpdir, "tmux-%d" % os.getuid(), "*")):
        r = subprocess.run([tmux, "-S", sock, "list-panes", "-a", "-F", "#{session_name} #{pane_pid}"],
                           capture_output=True, text=True)
        for line in r.stdout.splitlines():
            name, _, pid = line.rpartition(" ")
            if pid.isdigit():
                out.setdefault(name, []).append(int(pid))
    return out


UUID = r"[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}"


def resolve_pid(pid, procs, by_pid, panes):
    """Copilot session behind a terminal's foreground process: (cid, how) with how in
    {"", "tmux NAME", "view"}; "view" = a pane watching a session's state dir (watcher, status pane)."""
    if pid in by_pid:
        return by_pid[pid], ""
    args = procs.get(pid, (0, ""))[1]
    m = re.search(r"\btmux\b.*\ba(?:ttach)?(?:-session)?\b.*?-t\s*(\S+)", args)
    if m:
        name = m.group(1).split(":")[0]
        for pp in panes.get(name, []):
            if pp in by_pid:
                return by_pid[pp], "tmux " + name
            kids = [c for c, (ppid, _) in procs.items() if ppid == pp and c in by_pid]
            if kids:
                return by_pid[kids[0]], "tmux " + name
    m = re.search(r"session-state/(" + UUID + ")", args)
    if m:
        return m.group(1), "view"
    return None, ""


def workspace(cid):
    try:
        t = open(os.path.join(STATE, cid, "workspace.yaml")).read()
    except OSError:
        return {}
    d = {}
    for line in t.splitlines():
        k, _, v = line.partition(": ")
        if k in ("cwd", "name", "summary", "created_by_session_id"):
            d[k] = v.strip().strip("'\"")
    return d


def local_items(host):
    me = os.environ.get("REX_BLOCK")
    procs = process_table()
    by_pid, live = copilot_by_pid(procs)
    panes = tmux_panes()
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
                        blocks.append((s["session_id"], wlabel, b))

        def probe(x):
            sid, wlabel, b = x
            bid = b["block_id"]
            st = (rexj("block", "call", "-s", sid, "-b", bid, "program_status", "{}").get("records") or [{}])[0]
            title = rexj("block", "call", "-s", sid, "-b", bid, "title", "{}").get("title", "")
            title = title.replace(" - GitHub Copilot", "").replace(" - Waiting for background agents", "")
            cid, how = by_pid.get((st.get("owner") or {}).get("pid")), ""
            if not cid:
                pr = rexj("block", "call", "-s", sid, "-b", bid, "process", "{}")
                for pid in dict.fromkeys((pr.get(k) or {}).get("pid") for k in ("foreground", "child")):
                    cid, how = resolve_pid(pid, procs, by_pid, panes)
                    if cid:
                        break
            return dict(sid=sid, bid=bid, wlabel=wlabel, blabel=b.get("label") or "", app=st.get("app"),
                        state=st.get("state"), title=title, cid=cid, how=how)

        probed = list(ex.map(probe, blocks))
    shown = {r["cid"] for r in probed if r["cid"]}
    probed = [r for r in probed if r["bid"] != me]
    for s in sessions:
        sid, label = s["session_id"], s.get("label") or s["session_id"]
        rows = [r for r in probed if r["sid"] == sid]
        if not rows:
            continue
        blank = lambda r: not (r["cid"] or r["app"] or r["title"])
        rows = [r for r in rows if not blank(r) or not any(o is not r and o["wlabel"] == r["wlabel"] and not blank(o)
                                                            for o in rows)]
        # a status/watcher pane next to a Copilot session in the same tab adds nothing
        rows = [r for r in rows if r["how"] != "view" or not any(
            o is not r and o["wlabel"] == r["wlabel"] and o["cid"] and o["how"] != "view" for o in rows)]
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
            app = r["app"] or ("live view" if r["how"] == "view" else "copilot" if r["cid"] else "shell")
            sub = [x for x in (r["title"] if r["title"] != tab else "", ws.get("name", "") if not r["title"] else "",
                               app, r["how"] if r["how"] != "view" else "", r["state"] or "", short(ws.get("cwd", ""))) if x]
            items.append(dict(id="[" + " | ".join(ref) + "]", title=name, subtitle=" · ".join(sub),
                              icon="terminal", detail=host))
    # live Copilot sessions with no Rex tab of their own (detached tmux, in-process orchestrators, plain terminals)
    pane_of = {p: n for n, ps in panes.items() for p in ps}
    for cid, pid in sorted(live.items()):
        if cid in shown:
            continue
        ws = workspace(cid)
        where, p = "", pid
        for _ in range(4):
            if p in pane_of:
                where = "tmux " + pane_of[p]
                break
            p = procs.get(p, (1, ""))[0]
            if p <= 1:
                break
        if not where and ws.get("created_by_session_id"):
            where = "inside " + ws["created_by_session_id"][:8]
        name = (ws.get("name") or ws.get("summary") or cid[:8]) + (" (" + where + ")" if where else " (no tab)")
        ref = [tag + " " + name, "copilot " + cid] + ([short(ws["cwd"])] if ws.get("cwd") else [])
        sub = [x for x in ("copilot", where or "no Rex tab", short(ws.get("cwd", ""))) if x]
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
