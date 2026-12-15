"""Live BigQuery slot-usage pane for one GCP project (⌃⌘G, see rex-bqslots in macbookpro.nix).

Polls region INFORMATION_SCHEMA with the `bq` CLI every REFRESH seconds in a background thread
and draws: running jobs now, average slots in use per hour (48 h, from JOBS_TIMELINE so long
jobs count in the hours they actually ran), slot-hours per day (30 days) and the top tables of
the last 24 h. Query jobs only; script parents are excluded to avoid double counting. The last
result is cached so the pane draws instantly on open.
"""

import json
import os
import shutil
import subprocess
import sys
import threading
import time
from datetime import datetime, timedelta

PROJECT = os.environ.get("BQSLOTS_PROJECT", "king-antoine-carnec-dev")
REGION = os.environ.get("BQSLOTS_REGION", "region-eu")
REFRESH = int(os.environ.get("BQSLOTS_REFRESH", "120"))
BQ = os.environ.get("BQSLOTS_BQ", "bq")
CACHE = os.path.expanduser(f"~/.cache/rex-bqslots-{PROJECT}.json")
EIGHTHS = " ▁▂▃▄▅▆▇█"
B, D, R, BLUE, RED = "\033[1m", "\033[2m", "\033[0m", "\033[34m", "\033[31m"

IS = f"`{PROJECT}`.`{REGION}`.INFORMATION_SCHEMA"
BASE = "job_type = 'QUERY' AND IFNULL(statement_type, '') != 'SCRIPT'"
QUERY = f"""
WITH j AS (
  SELECT creation_time, state, user_email, total_slot_ms, total_bytes_billed,
         COALESCE(CONCAT(destination_table.dataset_id, '.', destination_table.table_id), '') AS dest,
         TIMESTAMP_DIFF(IFNULL(end_time, CURRENT_TIMESTAMP()), start_time, MILLISECOND) AS ms
  FROM {IS}.JOBS
  WHERE creation_time > TIMESTAMP_SUB(CURRENT_TIMESTAMP(), INTERVAL 30 DAY) AND {BASE}
)
SELECT 'day' AS k, FORMAT_DATE('%F', DATE(creation_time, 'Europe/London')) AS key,
       SUM(total_slot_ms) / 3.6e6 AS v, COUNT(*) AS n, SUM(total_bytes_billed) / POW(2, 40) AS tib
FROM j GROUP BY 2
UNION ALL
SELECT 'hour', FORMAT_TIMESTAMP('%F %H', TIMESTAMP_TRUNC(period_start, HOUR), 'Europe/London'),
       SUM(period_slot_ms) / 3.6e6, COUNT(DISTINCT job_id), 0
FROM {IS}.JOBS_TIMELINE
WHERE job_creation_time > TIMESTAMP_SUB(CURRENT_TIMESTAMP(), INTERVAL 7 DAY)
  AND period_start > TIMESTAMP_SUB(TIMESTAMP_TRUNC(CURRENT_TIMESTAMP(), HOUR), INTERVAL 47 HOUR) AND {BASE}
GROUP BY 2
UNION ALL
SELECT 'min', FORMAT_TIMESTAMP('%F %H:%M', TIMESTAMP_TRUNC(period_start, MINUTE), 'Europe/London'),
       SUM(period_slot_ms) / 6e4, COUNT(DISTINCT job_id), 0
FROM {IS}.JOBS_TIMELINE
WHERE job_creation_time > TIMESTAMP_SUB(CURRENT_TIMESTAMP(), INTERVAL 2 DAY)
  AND period_start > TIMESTAMP_SUB(CURRENT_TIMESTAMP(), INTERVAL 181 MINUTE) AND {BASE}
GROUP BY 2
UNION ALL
SELECT 'top', IF(dest = '' OR STARTS_WITH(dest, '_'), CONCAT('(no table) ', SPLIT(user_email, '@')[OFFSET(0)]), dest),
       SUM(total_slot_ms) / 3.6e6, COUNT(*), SUM(total_bytes_billed) / POW(2, 40)
FROM j WHERE creation_time > TIMESTAMP_SUB(CURRENT_TIMESTAMP(), INTERVAL 24 HOUR) GROUP BY 2
UNION ALL
SELECT 'run', SPLIT(user_email, '@')[OFFSET(0)],
       SUM(SAFE_DIVIDE(total_slot_ms, ms)), COUNT(*), SUM(total_bytes_billed) / POW(2, 40)
FROM j WHERE state != 'DONE' GROUP BY 2
"""


def fetch():
    r = subprocess.run(
        [BQ, "query", f"--project_id={PROJECT}", "--use_legacy_sql=false", "--format=json",
         "--max_rows=10000", "--quiet", QUERY],
        capture_output=True, text=True, timeout=180,
    )
    if r.returncode != 0:
        msg = (r.stderr or r.stdout or "bq failed").strip().splitlines()
        raise RuntimeError(msg[-1] if msg else "bq failed")
    out = {"day": {}, "hour": {}, "min": {}, "top": [], "run": [], "at": time.time()}
    for row in json.loads(r.stdout or "[]"):
        v = (float(row["v"] or 0), int(row["n"]), float(row["tib"] or 0))
        if row["k"] in ("day", "hour", "min"):
            out[row["k"]][row["key"]] = v
        else:
            out[row["k"]].append((row["key"], *v))
    return out


def fmt(x):
    return f"{x:,.0f}" if x >= 10 else f"{x:.1f}"


def nice_max(x):
    if x <= 0:
        return 1
    m = 10 ** len(str(int(x))) / 10
    for f in (1, 2, 2.5, 5, 10):
        if f * m >= x:
            return f * m
    return 10 * m


def bars(vals, width, height, ref=None):
    """Vertical bar chart with a y-axis; ref draws a dotted reference line."""
    top = nice_max(max(max(vals), ref or 0))
    ylab = max(len(fmt(top)), 3)
    rows = []
    rr = round(ref / top * height) if ref else None
    for r in range(height, 0, -1):
        line = ""
        for v in vals:
            fill = v / top * height - (r - 1)
            if fill >= 1:
                ch = "█"
            elif fill > 0:
                ch = EIGHTHS[max(1, int(fill * 8))]
            else:
                ch = "┄" if rr == r else " "
            line += ch
        lab = fmt(top) if r == height else (fmt(top / 2) if r == (height + 1) // 2 else "")
        rows.append(f"  {D}{lab:>{ylab}} ┤{R}{BLUE}{line}{R}")
    return rows, ylab


def now_chart(d, now, width, ref, height=8):
    """Slots in use per minute-bucket over the last 3 h; the main 'am I using too much' view."""
    mins = [now - timedelta(minutes=i) for i in range(179, -1, -1)]
    per = [d.get("min", {}).get(m.strftime("%Y-%m-%d %H:%M"), (0, 0, 0))[0] for m in mins]
    ncol = max(30, min(180, width - 10))
    step = -(-180 // ncol)
    ncol = 180 // step
    vals = [sum(per[i * step:(i + 1) * step]) / step for i in range(ncol)]
    rows, ylab = bars(vals, width, height, ref)
    rows.append(f"  {D}{0:>{ylab}} ┴{'─' * ncol}{R}")
    lab = [" "] * (ncol + 6)
    for i in range(1, ncol - 7):
        m = mins[i * step]
        if m.minute < step and all(c == " " for c in lab[max(0, i - 1):i + 6]):
            lab[i:i + 5] = list(m.strftime("%H:00"))
    lab[ncol - 3:ncol + 3] = list("now   ")
    rows.append(f"  {' ' * (ylab + 2)}{D}{''.join(lab).rstrip()}{R}")
    last5 = sum(per[-6:-1]) / 5
    return rows, last5, step


def hour_chart(d, now, width, height=7):
    """Vertical bars, one column (or more) per hour, y = average slots in use that hour."""
    hrs = [now - timedelta(hours=i) for i in range(47, -1, -1)]
    vals = [d["hour"].get(h.strftime("%Y-%m-%d %H"), (0, 0, 0))[0] for h in hrs]
    top = nice_max(max(vals))
    ylab = max(len(fmt(top)), 3)
    cw = max(1, min(3, (width - ylab - 4) // 48))
    rows = []
    for r in range(height, 0, -1):
        line = ""
        for v in vals:
            fill = v / top * height - (r - 1)
            ch = "█" if fill >= 1 else (EIGHTHS[max(1, int(fill * 8))] if fill > 0 else " ")
            if v > 0 and r == 1 and fill <= 0:
                ch = "▁"
            line += ch * cw
        lab = fmt(top) if r == height else (fmt(top / 2) if r == (height + 1) // 2 else "")
        rows.append(f"  {D}{lab:>{ylab}} ┤{R}{BLUE}{line}{R}")
    axis = "".join(("┬" if h.hour == 0 else "─") + "─" * (cw - 1) for h in hrs)
    rows.append(f"  {D}{0:>{ylab}} ┴{axis}{R}")
    lab = [" "] * (48 * cw + 6)
    for i, h in enumerate(hrs):
        txt = h.strftime("%a") if h.hour == 0 else (f"{h.hour:02d}" if h.hour % 6 == 0 else "")
        for k, c in enumerate(txt):
            if i * cw + k < len(lab):
                lab[i * cw + k] = c
    rows.append(f"  {' ' * (ylab + 2)}{D}{''.join(lab).rstrip()}{R}")
    return rows, max(vals), sum(vals)


def render(d, width, status=""):
    now = datetime.now()
    L = [f"{B} BigQuery slots · {PROJECT}{R}", f"{D} {REGION} · {status}{R}"]
    if d is None:
        return L + ["", "  loading…"]
    days = d["day"]
    keys30 = [(now.date() - timedelta(days=i)).isoformat() for i in range(29, -1, -1)]
    tot = lambda ks: sum(days.get(k, (0, 0, 0))[0] for k in ks)
    chart, peak, s48 = hour_chart(d, now, width)
    s24 = sum(d["hour"].get((now - timedelta(hours=i)).strftime("%Y-%m-%d %H"), (0, 0, 0))[0] for i in range(24))
    L += ["", f"  slot-hours  24 h {B}{fmt(s24)}{R}   7 d {B}{fmt(tot(keys30[-7:]))}{R}   30 d {B}{fmt(tot(keys30))}{R}"]
    run = sorted(d["run"], key=lambda r: -r[1])
    if run:
        L.append("  " + f"{RED}●{R} running: " + ", ".join(f"{u} {n} job{'s' * (n > 1)} ~{fmt(s)} slots" for u, s, n, _ in run))
    else:
        L.append(f"  {D}○ nothing running{R}")
    avg30 = tot(keys30) / 720
    nc, last5, step = now_chart(d, now, width, avg30)
    ratio = last5 / avg30 if avg30 else 0
    col = RED if ratio >= 3 else ("" if ratio >= 1 else D)
    L += ["", f"  {B}right now{R}  {col}{B}{fmt(last5)} slots{R} {D}(last 5 min){R}  = {col}{ratio:.1f}×{R} {D}your 30-day average of {fmt(avg30)}{R}",
          f"  {D}slots in use, last 3 h, {step}-min columns · ┄ = 30-day average{R}"] + nc
    L += ["", f"  {B}last 48 h{R} {D}average slots in use per hour · peak {fmt(peak)}{R}"] + chart

    L += ["", f"  {B}last 30 days{R} {D}slot-hours per day (bar ∝ √){R}"]
    dv = [days.get(k, (0, 0, 0)) for k in keys30]
    m = max(v[0] for v in dv) ** 0.5 or 1
    barw = max(8, width - 20)
    for k, (s, n, tib) in zip(keys30, dv):
        dt = datetime.fromisoformat(k)
        w = s ** 0.5 / m * barw
        bar = "█" * int(w) + EIGHTHS[int((w - int(w)) * 8)].strip()
        dim = D if dt.weekday() >= 5 else ""
        L.append(f"  {dim}{dt:%a %d}{R} {fmt(s):>7} {BLUE}{bar}{R}")

    L += ["", f"  {B}top tables, 24 h{R} {D}slot-h · jobs · TiB{R}"]
    for name, s, n, tib in sorted(d["top"], key=lambda r: -r[1])[:6]:
        if s >= 0.05:
            nm = name if len(name) <= width - 22 else "…" + name[-(width - 23):]
            L.append(f"  {fmt(s):>7} {n:>5} {tib:5.1f}  {nm}")
    return L


class Poller(threading.Thread):
    def __init__(self):
        super().__init__(daemon=True)
        self.data, self.err, self.busy = None, None, False
        try:
            with open(CACHE) as f:
                self.data = json.load(f)
        except Exception:
            pass

    def run(self):
        while True:
            self.busy = True
            try:
                self.data, self.err = fetch(), None
                os.makedirs(os.path.dirname(CACHE), exist_ok=True)
                with open(CACHE, "w") as f:
                    json.dump(self.data, f)
            except Exception as e:  # keep showing the last good data
                self.err = str(e)
            self.busy = False
            time.sleep(REFRESH)

    def status(self):
        at = self.data and self.data.get("at")
        s = f"updated {datetime.fromtimestamp(at):%H:%M}" if at else "no data yet"
        if self.busy:
            s += " · refreshing…"
        if self.err:
            s += f" · {RED}refresh failed: {self.err[:60]}{R}{D}"
        return s


def main():
    p = Poller()
    p.start()
    sys.stdout.write("\033[?25l")
    try:
        while True:
            cols, rows = shutil.get_terminal_size((80, 40))
            lines = render(p.data, cols, p.status())[: rows - 1]
            sys.stdout.write("\033[H" + "\n".join(l + "\033[K" for l in lines) + "\n\033[J")
            sys.stdout.flush()
            time.sleep(2)
    finally:
        sys.stdout.write("\033[?25h")


if __name__ == "__main__":
    if "--once" in sys.argv:
        print("\n".join(render(fetch(), shutil.get_terminal_size((80, 40)).columns, "once")))
    else:
        main()
