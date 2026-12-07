#!/usr/bin/env bash
# Runs one rex-job job on worker-bee (copied to ~/.rex-job/runner.sh by rex-job on every launch).
# Usage (from ~/PROJECT): runner.sh LABEL MEM_GB CPUS JOB   -- runs logs/JOB.cmd
#  1. Admission (memory): a job starts when either
#       a) booked --mem of running jobs plus this one fits in BUDGET_MEM (26) GB, or
#       b) overbooking: memory actually in use (user slice RSS, counting jobs started in the
#          last 3 min at their full booking) plus this job's --mem fits in OVERBOOK_PCT (80)%
#          of BUDGET_MEM, and total bookings stay <= MAX_BOOKED (39) GB.
#     Either way MemAvailable must have --mem + 2 GB. Bookings are padded peaks, so (b) uses
#     the idle part; if several jobs then peak together the 29 GB user-slice cap OOM-kills one
#     job (a rerun), instead of the VM hanging (it hung twice on 2026-12-07). CPU is soft: the job starts with
#     min(--cpus, free CPUs), queueing only if fewer than MIN_CPUS (2) are free.
#  2. Enforcement: runs the job in a cgroup scope (MemoryMax, no swap, CPUQuota=granted CPUs)
#     inside the user slice, so a job that outgrows its --mem is killed alone (rc=137).
#  3. Exit: success closes the tab; failure keeps it (2 h idle) for inspection. Each finished
#     job appends to ~/.rex-job/history.
#  Queue/start messages go to logs/JOB.log as well as the tab, so agents' waiters see them.
set -o pipefail
label=$1 mem=$2 cpus=$3 job=$4
L=$HOME/.rex-job
BUDGET_MEM=${REX_JOB_MEM_BUDGET:-26} BUDGET_CPU=${REX_JOB_CPU_BUDGET:-30}
OVERBOOK_PCT=${REX_JOB_OVERBOOK_PCT:-80} MAX_BOOKED=${REX_JOB_MAX_BOOKED:-39} RECENT_S=180
SLICE_STAT=/sys/fs/cgroup/memory/user.slice/user-$(id -u).slice/memory.stat
mkdir -p "$L/running" logs
log=logs/$job.log
: > "$log"
say() { echo "[rex-job] $*" | tee -a "$log"; }
MIN_CPUS=2; [ "$cpus" -lt $MIN_CPUS ] && MIN_CPUS=$cpus

if [ "$mem" -gt "$BUDGET_MEM" ]; then
  say "--mem ${mem}G exceeds the whole ${BUDGET_MEM}G budget; split the job or use fewer workers."
  echo "JOB_DONE rc=2" >> "$log"
  exec bash
fi

booked() {  # sum budgets of live jobs, dropping stale entries
  used_m=0 used_c=0 recent_m=0 now=$(date +%s)
  for f in "$L"/running/*; do
    [ -e "$f" ] || continue
    read -r m c p t _ < "$f"
    if kill -0 "$p" 2>/dev/null; then
      used_m=$((used_m + m)) used_c=$((used_c + c))
      [ $((now - t)) -lt $RECENT_S ] && recent_m=$((recent_m + m))
    else rm -f "$f"; fi
  done
  rss_mb=$(awk '$1=="total_rss"{print int($2/1048576)}' "$SLICE_STAT" 2>/dev/null); rss_mb=${rss_mb:-0}
  eff_mb=$((rss_mb + recent_m * 1024))
}

queued=0
while :; do
  exec 9>"$L/lock"; flock 9
  booked
  avail=$(awk '/MemAvailable/{print int($2/1048576)}' /proc/meminfo)
  free_c=$((BUDGET_CPU - used_c)); grant=$cpus; [ "$free_c" -lt "$grant" ] && grant=$free_c
  fits=0
  if [ $((used_m + mem)) -le "$BUDGET_MEM" ]; then fits=1
  elif [ $((eff_mb + mem * 1024)) -le $((BUDGET_MEM * 1024 * OVERBOOK_PCT / 100)) ] && [ $((used_m + mem)) -le "$MAX_BOOKED" ]; then fits=1
  fi
  if [ $fits -eq 1 ] && [ "$grant" -ge "$MIN_CPUS" ] && [ $((mem + 2)) -le "$avail" ]; then
    echo "$mem $grant $$ $(date +%s) $PWD/logs/$job.log" > "$L/running/$label"
    exec 9>&-
    break
  fi
  exec 9>&-
  if [ $queued -eq 0 ]; then
    say "QUEUED $(date +%T): needs ${mem}G (and >= ${MIN_CPUS} cpu); booked ${used_m}/${BUDGET_MEM}G ${used_c}/${BUDGET_CPU}cpu; in use $((eff_mb / 1024))G (overbook limit $((BUDGET_MEM * OVERBOOK_PCT / 100))G); MemAvailable ${avail}G. Starts when room frees up."
    queued=1
  fi
  sleep 30
done
t0=$(date +%s)
say "started $(date +%T) with ${mem}G, ${grant}/${cpus} cpu granted"
cpus=$grant

export OMP_NUM_THREADS=$cpus MKL_NUM_THREADS=$cpus OPENBLAS_NUM_THREADS=$cpus NUMEXPR_MAX_THREADS=$cpus \
  POLARS_MAX_THREADS=$cpus JULIA_NUM_THREADS=$cpus REX_JOB_CPUS=$cpus REX_JOB_MEM_GB=$mem
export -p > "logs/.$job.env"   # sudo resets the environment; the scope re-sources it
sudo -n systemd-run --quiet --scope --slice="user-$(id -u).slice" --uid="$(id -u)" --gid="$(id -g)" \
  -p MemoryMax="${mem}G" -p MemorySwapMax=0 -p CPUQuota="$((cpus * 100))%" \
  -- bash -c 'cd "$1" && . "logs/.$2.env" && exec bash "logs/$2.cmd"' _ "$PWD" "$job" 2>&1 | tee -a "$log"
rc=$?
rm -f "$L/running/$label" "logs/.$job.env"
echo "JOB_DONE rc=$rc" >> "$log"
echo "$label $rc $t0 $(date +%s) $mem $cpus $PWD/$log" >> "$L/history"   # shown by rex-jobq (⌃⌘J)
if [ $rc -eq 0 ]; then rex session kill "$label"; exit 0; fi
echo
if [ $rc -eq 137 ]; then
  echo "job killed (rc=137): most likely it exceeded its --mem ${mem}G budget. Measure peak memory on a small shard" \
    "(/usr/bin/time -v ... | grep Maximum), then relaunch with a larger --mem or fewer workers."
fi
# Keep the failed tab for inspection, but close it after 2 h idle so tabs don't pile up;
# the log and the history line (⌃⌘J queue view) keep the record.
echo "job failed (rc=$rc); log: $PWD/$log. This tab closes after ${REX_JOB_KEEP_FAILED_H:-2} h idle."
TMOUT=$(( ${REX_JOB_KEEP_FAILED_H:-2} * 3600 )) bash
rex session kill "$label"
