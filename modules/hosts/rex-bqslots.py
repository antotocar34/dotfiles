"""Live BigQuery slot-usage pane for one GCP project (⌃⌘G, see rex-bqslots in macbookpro.nix).

Polls region INFORMATION_SCHEMA.JOBS with the `bq` CLI every REFRESH seconds and draws:
running jobs now, slot-hours per hour (48 h), per day (30 days) and the top tables of the
last 24 h. Slot time is total_slot_ms of query jobs (script parents excluded to avoid double
counting), attributed to the job's creation time.
"""

import json
import os
import shutil
import subprocess
import sys
import time
from datetime import datetime, timedelta, timezone

PROJECT = os.environ.get("BQSLOTS_PROJECT", "king-antoine-carnec-dev")
REGION = os.environ.get("BQSLOTS_REGION", "region-eu")
REFRESH = int(os.environ.get("BQSLOTS_REFRESH", "120"))
BQ = os.environ.get("BQSLOTS_BQ", "bq")
BARS = " ▁▂▃▄▅▆▇█"

JOBS = f"`{PROJECT}`.`{REGION}`.INFORMATION_SCHEMA.JOBS"
BASE = "job_type = 'QUERY' AND IFNULL(statement_type, '') != 'SCRIPT'"
QUERY = f"""
WITH j AS (
  SELECT creation_time, state, user_email, total_slot_ms, total_bytes_billed,
         COALESCE(CONCAT(destination_table.dataset_id, '.', destination_table.table_id), '') AS dest,
         TIMESTAMP_DIFF(IFNULL(end_time, CURRENT_TIMESTAMP()), start_time, MILLISECOND) AS ms
  FROM {JOBS}
  WHERE creation_time > TIMESTAMP_SUB(CURRENT_TIMESTAMP(), INTERVAL 30 DAY) AND {BASE}
)
SELECT 'day' AS k, FORMAT_DATE('%F', DATE(creation_time, 'Europe/London')) AS key,
       SUM(total_slot_ms) / 3.6e6 AS slot_h, COUNT(*) AS n, SUM(total_bytes_billed) / POW(2, 40) AS tib
FROM j GROUP BY 2
UNION ALL
SELECT 'hour', FORMAT_TIMESTAMP('%F %H', TIMESTAMP_TRUNC(creation_time, HOUR), 'Europe/London'),
       SUM(total_slot_ms) / 3.6e6, COUNT(*), SUM(total_bytes_billed) / POW(2, 40)
FROM j WHERE creation_time > TIMESTAMP_SUB(CURRENT_TIMESTAMP(), INTERVAL 48 HOUR) GROUP BY 2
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
        raise RuntimeError((r.stderr or r.stdout).strip().splitlines()[-1] if (r.stderr or r.stdout) else "bq failed")
    rows = json.loads(r.stdout or "[]")
    out = {"day": {}, "hour": {}, "top": [], "run": []}
    for row in rows:
        v = (float(row["slot_h"] or 0), int(row["n"]), float(row["tib"] or 0))
        if row["k"] in ("day", "hour"):
            out[row["k"]][row["key"]] = v
        else:
            out[row["k"]].append((row["key"], *v))
    return out


def fmt_h(x):
    return f"{x:,.0f}" if x >= 10 else f"{x:.1f}"


def spark(vals):
    m = max(vals) if vals and max(vals) > 0 else 1
    return "".join(BARS[max(1, min(8, int(round(v / m * 8))))] if v > 0 else "·" for v in vals)


def render(d, width, err=None, fetched=None):
    now = datetime.now()
    L = []
    stamp = (fetched or now).strftime("%H:%M")
    L.append(f"\033[1m BigQuery slots · {PROJECT}\033[0m")
    L.append(f"\033[2m {REGION} · updated {stamp} · every {REFRESH // 60} min\033[0m")
    if err:
        L.append(f"\033[31m  last refresh failed: {err[:width - 24]}\033[0m")
    if d is None:
        return L
    days = d["day"]
    today = now.date()
    keys30 = [(today - timedelta(days=i)).isoformat() for i in range(29, -1, -1)]
    tot = lambda ks: sum(days.get(k, (0, 0, 0))[0] for k in ks)
    s24 = sum(v[0] for k, v in d["hour"].items() if k >= (now - timedelta(hours=24)).strftime("%Y-%m-%d %H"))
    L.append("")
    L.append(f"  slot-hours   24 h \033[1m{fmt_h(s24)}\033[0m   7 d \033[1m{fmt_h(tot(keys30[-7:]))}\033[0m"
             f"   30 d \033[1m{fmt_h(tot(keys30))}\033[0m")
    L.append(f"  \033[2m30-day average ≈ {tot(keys30) / 720:,.0f} slots busy non-stop\033[0m")
    run = sorted(d["run"], key=lambda r: -r[1])
    if run:
        L.append("  running now: " + ", ".join(f"{u} {n} job{'s' * (n > 1)} ~{s:,.0f} slots" for u, s, n, _ in run))
    else:
        L.append("  \033[2mrunning now: nothing\033[0m")

    L.append("")
    hrs = [(now - timedelta(hours=i)).strftime("%Y-%m-%d %H") for i in range(47, -1, -1)]
    hv = [d["hour"].get(h, (0, 0, 0))[0] for h in hrs]
    L.append(f"  \033[1mlast 48 h\033[0m slot-h/hour, peak {fmt_h(max(hv))}")
    L.append("  " + spark(hv))
    ticks = "".join(("|" if h[-2:] == "00" else ("'" if h[-2:] == "12" else " ")) for h in hrs) + "  | 00h ' 12h"
    L.append("  \033[2m" + ticks + "\033[0m")

    L.append("")
    L.append("  \033[1mlast 30 days\033[0m slot-h/day \033[2m(bar ∝ √)\033[0m")
    dv = [days.get(k, (0, 0, 0)) for k in keys30]
    m = max(v[0] for v in dv) ** 0.5 or 1
    barw = max(8, width - 20)
    for k, (s, n, tib) in list(zip(keys30, dv))[-min(30, 14 if width < 60 else 30):]:
        dt = datetime.fromisoformat(k)
        w = s ** 0.5 / m * barw
        bar = "█" * int(w) + ("▌" if w - int(w) >= 0.5 else "")
        dim = "\033[2m" if dt.weekday() >= 5 else ""
        L.append(f"  {dim}{dt:%a %d}\033[0m {fmt_h(s):>7} \033[34m{bar}\033[0m")

    L.append("")
    L.append("  \033[1mtop tables, 24 h\033[0m \033[2mslot-h · jobs · TiB\033[0m")
    for name, s, n, tib in sorted(d["top"], key=lambda r: -r[1])[:6]:
        if s < 0.05:
            continue
        nm = name if len(name) <= width - 22 else "…" + name[-(width - 23):]
        L.append(f"  {fmt_h(s):>7}  {n:>4}  {tib:5.1f}  {nm}")
    return L


def main():
    data, err, fetched, last = None, None, None, 0.0
    while True:
        if time.time() - last >= REFRESH:
            try:
                data, err, fetched = fetch(), None, datetime.now()
            except Exception as e:  # keep showing the last good data
                err = str(e)
            last = time.time()
        cols, rows = shutil.get_terminal_size((80, 40))
        lines = render(data, cols, err, fetched)
        sys.stdout.write("\033[H\033[2J" + "\n".join(lines[:rows - 1]) + "\n")
        sys.stdout.flush()
        time.sleep(5)


if __name__ == "__main__":
    if "--once" in sys.argv:
        print("\n".join(render(fetch(), shutil.get_terminal_size((100, 40)).columns)))
    else:
        main()
