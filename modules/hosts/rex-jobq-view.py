"""⌃⌘J pane: live rex-job board for worker-bee; click a job (or ↑/↓ then Enter) to open its log.

Usage: python3 rex-jobq-view.py BOARD_PY OPENER
Fetches the board every 5 s by piping BOARD_PY (rex-jobq-board.py) to python3 on worker-bee over
ssh. The board ends with "\\x1e" + JSON [[line, label, log], ...]; a click on one of those lines runs
OPENER LABEL LOG, which shows that job's log in the "jobs" Rex session.
"""
import json
import os
import re
import select
import shutil
import signal
import subprocess
import sys
import termios
import threading
import time
import tty

BOARD, OPENER = sys.argv[1], sys.argv[2]
ENV = dict(os.environ, WB_NO_WAKE="1")
SSH = ["/usr/bin/ssh", "-o", "BatchMode=yes", "-o", "ConnectTimeout=10", "-o", "ControlMaster=auto",
       "-o", "ControlPath=%s/.ssh/cm-jobq-%%C" % os.path.expanduser("~"), "-o", "ControlPersist=60", "worker-bee"]
DIM, REV, R = "\033[2m", "\033[7m", "\033[0m"
MOUSE = re.compile(rb"\x1b\[<(\d+);(\d+);(\d+)([Mm])")

state = {"lines": ["loading…"], "jobs": {}, "sel": None, "msg": "", "msg_t": 0}
lock = threading.Lock()
wake = threading.Event()


def vm_status():
    try:
        return subprocess.run(
            ["gcloud", "compute", "instances", "describe", "worker-bee", "--zone", "europe-west1-d",
             "--project", "king-antoine-test-sandbox", "--format=value(status)"],
            capture_output=True, text=True, timeout=15,
            env=dict(ENV, PATH=ENV.get("PATH", "") + ":" + os.path.expanduser("~/.nix-profile/bin"))).stdout.strip() or "off VPN?"
    except Exception:
        return "off VPN?"


def fetch():
    while True:
        cols, rows = shutil.get_terminal_size()
        try:
            with open(BOARD, "rb") as f:
                p = subprocess.run(SSH + ["python3 - %d %d" % (cols, rows - 1)], stdin=f,
                                   capture_output=True, timeout=30, env=ENV)
            out = p.stdout.decode("utf8", "replace")
            if p.returncode != 0 or not out:
                raise RuntimeError(p.stderr.decode("utf8", "replace").strip()[:200])
            text, _, meta = out.partition("\x1e")
            jobs = {int(i): (label, log) for i, label, log in json.loads(meta or "[]")}
            lines = text.split("\n")
        except Exception as e:
            lines = ["worker-bee unreachable (%s): %s" % (time.strftime("%H:%M:%S"), vm_status()),
                     "💤 if SUSPENDED: any ssh to worker-bee, rex-job or wb-awake wakes it. Dashboards don't.",
                     DIM + str(e)[:cols] + R]
            jobs = {}
        with lock:
            state["lines"], state["jobs"] = lines, jobs
        wake.set()
        time.sleep(5)


def labels():
    seen = []
    for i in sorted(state["jobs"]):
        lab = state["jobs"][i][0]
        if lab not in seen:
            seen.append(lab)
    return seen


def render():
    cols, rows = shutil.get_terminal_size()
    with lock:
        lines, jobs, sel = list(state["lines"]), state["jobs"], state["sel"]
        msg = state["msg"] if time.time() - state["msg_t"] < 4 else ""
    first = {}
    for i in sorted(jobs):
        first.setdefault(jobs[i][0], i)
    if sel in first and first[sel] < len(lines):
        i = first[sel]
        lines[i] = REV + re.sub(r"\x1b\[[0-9;]*m", "", lines[i]) + R
    lines = lines[: rows - 1]
    foot = msg or "click a job, or ↑/↓ + Enter, to open its log (Rex session 'jobs')"
    buf = "\033[H\033[2J" + "\n".join(lines) + "\033[%d;1H" % rows + DIM + foot[:cols] + R
    sys.stdout.write(buf)
    sys.stdout.flush()


def open_job(label):
    with lock:
        log = next((lg for lab, lg in state["jobs"].values() if lab == label), None)
        state["sel"], state["msg"], state["msg_t"] = label, "opening %s …" % label, time.time()
    if log:
        with open(os.path.expanduser("~/Library/Logs/rex-jobq-open.log"), "a") as err:
            subprocess.Popen([OPENER, label, log], stdout=err, stderr=err, start_new_session=True)


def move(d):
    labs = labels()
    if not labs:
        return
    with lock:
        cur = labs.index(state["sel"]) if state["sel"] in labs else (-1 if d > 0 else len(labs))
        state["sel"] = labs[max(0, min(len(labs) - 1, cur + d))]


def handle(data):
    for m in MOUSE.finditer(data):
        b, _x, y, kind = int(m.group(1)), int(m.group(2)), int(m.group(3)), m.group(4)
        if kind == b"M" and b & 0b11 == 0 and not b & 64:  # left press, not wheel/drag
            with lock:
                job = state["jobs"].get(y - 1)
            if job:
                open_job(job[0])
    data = MOUSE.sub(b"", data)
    if b"\x1b[A" in data or b"k" in data:
        move(-1)
    if b"\x1b[B" in data or b"j" in data:
        move(1)
    if b"\r" in data or b"\n" in data:
        with lock:
            sel = state["sel"]
        if sel:
            open_job(sel)


def main():
    fd = sys.stdin.fileno()
    old = termios.tcgetattr(fd)

    def restore(*_):
        sys.stdout.write("\033[?1000l\033[?1006l\033[?25h\033[?1049l")
        sys.stdout.flush()
        termios.tcsetattr(fd, termios.TCSADRAIN, old)
        os._exit(0)

    for s in (signal.SIGTERM, signal.SIGHUP, signal.SIGINT):
        signal.signal(s, restore)
    signal.signal(signal.SIGWINCH, lambda *_: wake.set())
    tty.setcbreak(fd)
    sys.stdout.write("\033[?1049h\033[?25l\033[?1000h\033[?1006h")
    threading.Thread(target=fetch, daemon=True).start()
    try:
        while True:
            r, _, _ = select.select([fd], [], [], 0.25)
            if r:
                handle(os.read(fd, 1024))
                wake.set()
            if wake.is_set() or time.time() - state["msg_t"] < 4.5:
                wake.clear()
                render()
    finally:
        restore()


main()
