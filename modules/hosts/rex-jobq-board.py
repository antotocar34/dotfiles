# Prints the rex-job queue on worker-bee (piped over ssh by rex-jobq; python3.8, stdlib only).
# Usage: python3 - COLUMNS [ROWS] < rex-jobq-board.py
# After the board it prints "\x1e" and a JSON list of [line, label, log] so the viewer
# (rex-jobq-view.py) can open a job's log when its line is clicked.
import glob
import json
import os
import re
import subprocess
import sys
import time

W = int(sys.argv[1]) if len(sys.argv) > 1 else 80
H = int(sys.argv[2]) if len(sys.argv) > 2 else 1000
HOME = os.path.expanduser("~")
L = HOME + "/.rex-job"
UID = os.getuid()
MEM_BUDGET, CPU_BUDGET = 26, 30
OVERBOOK_PCT, MAX_BOOKED, RECENT_S = 80, 39, 180  # keep in sync with rex-job-runner.sh
CG = "/sys/fs/cgroup"
SLICE = "user.slice/user-%d.slice" % UID
B, DIM, R, G, Y, RED, C = "\033[1m", "\033[2m", "\033[0m", "\033[32m", "\033[33m", "\033[31m", "\033[36m"
ANSI = re.compile(r"\x1b\[[0-9;?]*[A-Za-z]|\r")
HZ = os.sysconf("SC_CLK_TCK")
BOOT = time.time() - float(open("/proc/uptime").read().split()[0])


def rd(p, default=""):
    try:
        with open(p) as f:
            return f.read()
    except OSError:
        return default


def alive(pid):
    return os.path.exists("/proc/%s" % pid)


def started(pid):
    st = rd("/proc/%s/stat" % pid).rsplit(")", 1)
    return BOOT + int(st[1].split()[19]) / HZ if len(st) == 2 else time.time()


def age(sec):
    sec = int(max(sec, 0))
    return "%dm" % (sec // 60) if sec < 6000 else "%dh%02d" % (sec // 3600, sec % 3600 // 60)


def last_line(log):
    try:
        with open(log, "rb") as f:
            f.seek(0, 2)
            f.seek(max(f.tell() - 4096, 0))
            lines = [ANSI.sub("", x).strip() for x in f.read().decode("utf8", "replace").splitlines()]
    except OSError:
        return ""
    lines = [x for x in lines if x and not x.startswith("JOB_DONE")]
    return lines[-1] if lines else ""


def context(log):
    for line in rd(log[:-4] + ".context").splitlines():
        if line.startswith("context:"):
            return line[8:].strip()
    return ""


def bar(used, total, width, color):
    n = int(round(width * min(used / total, 1))) if total else 0
    return color + "█" * n + DIM + "░" * (width - n) + R


def cut(s, n):
    return s if len(s) <= n else s[: max(n - 1, 0)] + "…"


# Running jobs from the ledger: "mem cpus runner_pid epoch log".
running = []
for f in sorted(glob.glob(L + "/running/*")):
    parts = rd(f).split()
    if len(parts) >= 5 and alive(parts[2]):
        running.append(dict(label=os.path.basename(f), mem=int(parts[0]), cpus=int(parts[1]),
                            pid=parts[2], t0=int(parts[3]), log=parts[4]))

# Map each job to its cgroup scope: the scope's processes descend from the job's runner pid.
ppid = {}
for p in glob.glob("/proc/[0-9]*/stat"):
    st = rd(p).rsplit(")", 1)
    if len(st) == 2:
        ppid[p.split("/")[2]] = st[1].split()[1]
runner_log = {j["pid"]: j["log"] for j in running}
scopes = {}
for d in glob.glob("%s/memory/%s/run-*.scope" % (CG, SLICE)):
    for pid in rd(d + "/cgroup.procs").split()[:1]:
        x, hops = pid, 0
        while x in ppid and x not in runner_log and hops < 30:
            x, hops = ppid[x], hops + 1
        if x in runner_log:
            scopes[runner_log[x]] = os.path.basename(d)


def scope_stats(name):
    st = dict(x.split() for x in rd("%s/memory/%s/%s/memory.stat" % (CG, SLICE, name)).splitlines() if " " in x)
    return int(st.get("total_rss", 0)) / 2**30


def cpuacct(name):
    v = rd("%s/cpu,cpuacct/%s/%s/cpuacct.usage" % (CG, SLICE, name), "0").strip()
    return int(v or 0)


# CPU use = cpuacct delta since the previous board call (state file), so a poll doesn't sleep;
# only a first or stale call samples for 0.2 s.
CPU_STATE = L + "/board-cpu.json"
try:
    prev = json.loads(rd(CPU_STATE, "{}"))
except ValueError:
    prev = {}
now = time.time()
if not 0.5 <= now - prev.get("t", 0) <= 60:
    prev = {"t": now, "c": {s: cpuacct(s) for s in scopes.values()}}
    time.sleep(0.2)
    now = time.time()
cur = {s: cpuacct(s) for s in scopes.values()}
dt = now - prev["t"]
for j in running:
    s = scopes.get(j["log"])
    j["rss"] = scope_stats(s) if s else None
    j["cpu_used"] = (cur[s] - prev["c"][s]) / 1e9 / dt if s and s in prev["c"] else None
try:
    with open(CPU_STATE + ".tmp", "w") as f:
        json.dump({"t": now, "c": cur}, f)
    os.replace(CPU_STATE + ".tmp", CPU_STATE)
except OSError:
    pass

# Queued: runner.sh processes without a ledger entry.
booked_labels = {j["label"] for j in running}
finished_at = {}  # label -> last finish time, to skip runners that finished but linger (old tab runners)
for line in rd(L + "/history").splitlines()[-500:]:
    p_ = line.split()
    if len(p_) >= 4:
        finished_at[p_[0]] = int(p_[3])
queued = []
for p in glob.glob("/proc/[0-9]*/cmdline"):
    a = rd(p).split("\0")
    if len(a) >= 6 and a[1].endswith("/.rex-job/runner.sh") and a[2] not in booked_labels:
        pid = p.split("/")[2]
        try:
            cwd = os.readlink("/proc/%s/cwd" % pid)
        except OSError:
            continue
        log = "%s/logs/%s.log" % (cwd, a[5])
        if finished_at.get(a[2], 0) >= started(pid):
            continue
        q = last_line(log)
        if q.startswith("[rex-job] started") or "JOB_DONE" in rd(log)[-200:]:
            continue
        queued.append(dict(label=a[2], mem=int(a[3]), cpus=int(a[4]), t0=started(pid), log=log))

hist = []
for line in rd(L + "/history").splitlines()[-200:]:
    p = line.split()
    if len(p) >= 6:
        hist.append(dict(label=p[0], rc=int(p[1]), t0=int(p[2]), t1=int(p[3]), mem=p[4], cpus=p[5],
                         log=p[6] if len(p) > 6 else ""))
hist = [h for h in hist if time.time() - h["t1"] < 24 * 3600][-8:][::-1]

# Heavy processes outside rex-job scopes (bypassed the queue).
rogue = {}
for p in glob.glob("/proc/[0-9]*/status"):
    st = rd(p)
    if not st:
        continue
    kv = dict(x.split(":", 1) for x in st.splitlines() if ":" in x)
    if kv.get("Uid", "").split()[:1] != [str(UID)]:
        continue
    rss = int(kv.get("VmRSS", "0 kB").split()[0]) / 2**20
    if rss < 0.3:
        continue
    pid = p.split("/")[2]
    if "run-" in rd("/proc/%s/cgroup" % pid):
        continue
    name = " ".join(rd("/proc/%s/cmdline" % pid).split("\0")[:3]).strip()
    if not name or "copilot" in name or "btop" in name:
        continue
    r = rogue.setdefault(name, [0, 0])
    r[0] += rss
    r[1] += 1

mi = dict((x.split(":")[0], int(x.split()[1])) for x in rd("/proc/meminfo").splitlines())
mem_total, mem_avail = mi["MemTotal"] / 2**20, mi["MemAvailable"] / 2**20
load = rd("/proc/loadavg").split()[0]
bm = sum(j["mem"] for j in running)
bc = sum(j["cpus"] for j in running)
real = sum(j["rss"] or 0 for j in running)
st = dict(x.split() for x in rd("%s/memory/%s/memory.stat" % (CG, SLICE)).splitlines() if " " in x)
slice_rss = int(st.get("total_rss", 0)) / 2**30
eff = slice_rss + sum(j["mem"] for j in running if time.time() - j["t0"] < RECENT_S)
ob_lim = MEM_BUDGET * OVERBOOK_PCT / 100

out = []  # (text, job or None)


def add(text, job=None):
    out.append((text, job))

bw = max(min(W - 34, 30), 8)
add(B + "worker-bee jobs" + R + DIM + "  %s   load %s  %d CPUs" % (time.strftime("%H:%M:%S"), load, os.cpu_count()) + R)
add("mem booked %s %2d/%dG" % (bar(bm, MEM_BUDGET, bw, RED if bm > MEM_BUDGET else Y if bm == MEM_BUDGET else G), bm, MEM_BUDGET)
           + (DIM + " overbooked" + R if bm > MEM_BUDGET else ""))
add("mem in use %s %4.1fG " % (bar(slice_rss, MEM_BUDGET, bw, C), slice_rss)
           + DIM + "(jobs %.1fG; overbook to %.0fG)" % (real, ob_lim) + R)
add("cpu booked %s %2d/%d" % (bar(bc, CPU_BUDGET, bw, Y if bc >= CPU_BUDGET else G), bc, CPU_BUDGET))
# Auto-sleep state from wb-idle-check.sh: "busy|idle|suspending|disabled EPOCH LIMIT_S REST".
sl = rd(HOME + "/.wb-sleep/status").split(None, 3)
dry = os.path.exists(HOME + "/.wb-sleep/dry-run")
if sl and sl[0] == "busy" and len(sl) == 4:
    add(DIM + ("sleep      awake: " + sl[3])[:W] + R)
elif sl and sl[0] == "idle" and len(sl) == 4:
    idle, lim = int(sl[3]), int(sl[2])
    add((Y if idle > lim / 2 else DIM) + "sleep      idle %d min; suspends at %d min%s" % (idle // 60, lim // 60, " (dry-run)" if dry else "") + R)
elif sl:
    add(Y + "sleep      " + sl[0] + R)
add("")

lw = max(min(max([len(j["label"]) for j in running + queued + hist] + [10]), W - 34), 10)
add(B + G + "RUNNING (%d)" % len(running) + R)
if running:
    add(DIM + "%-*s %11s %9s %5s" % (lw, "job", "mem use/bk", "cpu use/bk", "age") + R)
for j in sorted(running, key=lambda j: j["t0"]):
    rss = "%5.1f/%-2dG" % (j["rss"], j["mem"]) if j["rss"] is not None else "    ?/%-2dG" % j["mem"]
    cpu = "%4.1f/%-2d" % (j["cpu_used"], j["cpus"]) if j["cpu_used"] is not None else "   ?/%-2d" % j["cpus"]
    col = RED if j["rss"] and j["rss"] > 0.9 * j["mem"] else ""
    add("%-*s %s%11s%s %9s %5s" % (lw, cut(j["label"], lw), col, rss, R, cpu, age(time.time() - j["t0"])), j)
    cx = context(j["log"])
    if cx:
        add(C + DIM + "  ┊ " + cut(cx, W - 5) + R, j)
    ll = last_line(j["log"])
    if ll:
        add(DIM + "  └ " + cut(ll, W - 5) + R, j)
if not running:
    add(DIM + "  none" + R)

add("")
add(B + Y + "QUEUED (%d)" % len(queued) + R)
for q in sorted(queued, key=lambda q: q["t0"]):
    fits = bm + q["mem"] <= MEM_BUDGET or (eff + q["mem"] <= ob_lim and bm + q["mem"] <= MAX_BOOKED)
    why = "mem" if not fits or q["mem"] + 2 > mem_avail else "cpu"
    add("%-*s %3dG %2dcpu  waiting %s on %s" % (lw, cut(q["label"], lw), q["mem"], q["cpus"], age(time.time() - q["t0"]), why), q)
    cx = context(q["log"])
    if cx:
        add(C + DIM + "  ┊ " + cut(cx, W - 5) + R, q)
if not queued:
    add(DIM + "  none" + R)

add("")
add(B + "FINISHED (24h)" + R)
for h in hist:
    ok = h["rc"] == 0
    mark = (G + "✓" if ok else RED + "✗") + R
    hint = "" if ok else (RED + "  OOM: over --mem" + R if h["rc"] == 137 else RED + "  failed" + R)
    add("%s %-*s rc=%-3d %s  took %s%s" % (mark, lw - 2, cut(h["label"], lw - 2), h["rc"],
                                                  time.strftime("%H:%M", time.localtime(h["t1"])), age(h["t1"] - h["t0"]), hint), h if h["log"] else None)
if not hist:
    add(DIM + "  none recorded yet" + R)

big = sorted(rogue.items(), key=lambda kv: -kv[1][0])
if big:
    add("")
    add(B + RED + "OUTSIDE rex-job (≥0.3G)" + R)
    for name, (rss, n) in big[:5]:
        add("%5.1fG %2dx %s" % (rss, n, cut(name, W - 12)))

for mark in ("  └ ", "  ┊ "):  # fit the pane: drop last-log lines, then context lines, then cut the bottom
    if len(out) > H:
        out = [x for x in out if mark not in x[0]]
if len(out) > H:
    out = out[: H - 1] + [(DIM + "… (pane too short)" + R, None)]
text = "\n".join(x[0] for x in out)
meta, line = [], 0
for x in out:  # an entry can span several lines; map every screen line of a job to it
    n = x[0].count("\n") + 1
    if x[1]:
        meta += [[line + k, x[1]["label"], x[1]["log"]] for k in range(n)]
    line += n
sys.stdout.write(text + "\n\x1e" + json.dumps(meta))
