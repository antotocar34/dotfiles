"""⌃⌘J pane: live rex-job board for worker-bee (Textual). Click a job, or ↑/↓ then Enter, to open its log.

Usage: python3 rex-jobq-view.py BOARD_PY OPENER
Fetches the board every 5 s by piping BOARD_PY (rex-jobq-board.py) to python3 on worker-bee over
ssh. The board ends with "\\x1e" + JSON [[line, label, log], ...]. Consecutive lines of one job
become one clickable block; activating it runs OPENER LABEL LOG, which shows that job's log in the
"jobs" Rex session. Errors from OPENER go to ~/Library/Logs/rex-jobq-open.log.
"""
import json
import os
import subprocess
import sys
import time

from rich.text import Text
from textual import on, work
from textual.app import App, ComposeResult
from textual.binding import Binding
from textual.containers import VerticalScroll
from textual.widgets import Static

BOARD, OPENER = sys.argv[1], sys.argv[2]
ENV = dict(os.environ, WB_NO_WAKE="1")
SSH = ["/usr/bin/ssh", "-o", "BatchMode=yes", "-o", "ConnectTimeout=10", "-o", "ControlMaster=auto",
       "-o", "ControlPath=%s/.ssh/cm-jobq-%%C" % os.path.expanduser("~"), "-o", "ControlPersist=60", "worker-bee"]
LOGF = os.path.expanduser("~/Library/Logs/rex-jobq-open.log")


def ansi(lines):
    return Text.from_ansi("\n".join(lines), no_wrap=True, overflow="ellipsis")


def vm_status():
    try:
        return subprocess.run(
            ["gcloud", "compute", "instances", "describe", "worker-bee", "--zone", "europe-west1-d",
             "--project", "king-antoine-test-sandbox", "--format=value(status)"],
            capture_output=True, text=True, timeout=15,
            env=dict(ENV, PATH=ENV.get("PATH", "") + ":" + os.path.expanduser("~/.nix-profile/bin"))).stdout.strip() or "off VPN?"
    except Exception:
        return "off VPN?"


class Job(Static, can_focus=True):
    def __init__(self, label, log, lines):
        super().__init__(ansi(lines), classes="job")
        self.job_label, self.job_log = label, log

    def on_click(self):
        self.focus()
        self.app.open_job(self)


class Board(App):
    CSS = """
    Screen { background: $background; }
    #board { scrollbar-size-vertical: 1; }
    .plain { height: auto; }
    Job { height: auto; }
    Job:hover { background: $boost; }
    Job:focus { background: $accent 30%; }
    #foot { dock: bottom; height: 1; color: $text-muted; }
    """
    BINDINGS = [
        Binding("up,k", "focus_previous", "prev", show=False),
        Binding("down,j", "focus_next", "next", show=False),
        Binding("enter", "open", "open", show=False),
        Binding("q", "quit", "quit", show=False),
    ]
    HINT = "click a job, or ↑/↓ + Enter, to open its log (Rex session 'jobs')"

    def compose(self) -> ComposeResult:
        board = VerticalScroll(Static("loading…", classes="plain"), id="board")
        board.can_focus = False
        yield board
        yield Static(self.HINT, id="foot")

    def on_mount(self):
        self.theme = "textual-dark"
        self.fetch()

    @work(thread=True, exclusive=True)
    def fetch(self):
        while True:
            w, h = self.size.width or 80, self.size.height or 40
            try:
                with open(BOARD, "rb") as f:
                    p = subprocess.run(SSH + ["python3 - %d %d" % (w - 1, h - 1)], stdin=f,
                                       capture_output=True, timeout=30, env=ENV)
                out = p.stdout.decode("utf8", "replace")
                if p.returncode != 0 or not out:
                    raise RuntimeError(p.stderr.decode("utf8", "replace").strip()[:200])
                text, _, meta = out.partition("\x1e")
                jobs = {int(i): (label, log) for i, label, log in json.loads(meta or "[]")}
                lines = text.rstrip("\n").split("\n")
            except Exception as e:
                lines = ["worker-bee unreachable (%s): %s" % (time.strftime("%H:%M:%S"), vm_status()),
                         "💤 if SUSPENDED: any ssh to worker-bee, rex-job or wb-awake wakes it. Dashboards don't.",
                         "\033[2m%s\033[0m" % e]
                jobs = {}
            self.call_from_thread(self.show, lines, jobs)
            time.sleep(5)

    def show(self, lines, jobs):
        if (lines, jobs) == getattr(self, "_last", None):
            return
        self._last = (lines, jobs)
        # group consecutive lines into plain text runs and one block per job
        blocks, cur = [], None
        for i, line in enumerate(lines):
            key = jobs.get(i)
            if cur and cur[0] == key:
                cur[1].append(line)
            else:
                cur = (key, [line])
                blocks.append(cur)
        focused = self.focused.job_label if isinstance(self.focused, Job) else None
        board = self.query_one("#board")
        with self.batch_update():
            board.remove_children()
            widgets = [Job(k[0], k[1], ls) if k else Static(ansi(ls), classes="plain") for k, ls in blocks]
            board.mount_all(widgets)
        if focused:
            again = [w for w in widgets if isinstance(w, Job) and w.job_label == focused]
            if again:
                self.call_after_refresh(again[0].focus, scroll_visible=False)

    def action_open(self):
        if isinstance(self.focused, Job):
            self.open_job(self.focused)

    def open_job(self, job):
        self.query_one("#foot").update("opening %s …" % job.job_label)
        self.set_timer(4, lambda: self.query_one("#foot").update(self.HINT))
        with open(LOGF, "a") as err:
            subprocess.Popen([OPENER, job.job_label, job.job_log], stdout=err, stderr=err, start_new_session=True)


if __name__ == "__main__":
    Board().run()
