#!/usr/bin/env bash
# Runs one rex-job job on worker-bee (copied to ~/.rex-job/runner.sh by rex-job on every launch).
# Usage (from ~/PROJECT): runner.sh LABEL MEM_GB CPUS JOB   -- runs logs/JOB.cmd
#  1. Admission: waits until the booked budgets of running jobs plus this one fit in
#     BUDGET_MEM GB / BUDGET_CPU CPUs and MemAvailable has room, so jobs queue instead of
#     OOM-hanging the VM (it hung twice on 2026-12-07).
#  2. Enforcement: runs the job in a cgroup scope (MemoryMax, no swap, CPUQuota) inside the
#     user slice, so a job that outgrows its --mem is killed alone (rc=137).
set -o pipefail
label=$1 mem=$2 cpus=$3 job=$4
L=$HOME/.rex-job
BUDGET_MEM=${REX_JOB_MEM_BUDGET:-26} BUDGET_CPU=${REX_JOB_CPU_BUDGET:-30}
mkdir -p "$L/running"

if [ "$mem" -gt "$BUDGET_MEM" ] || [ "$cpus" -gt "$BUDGET_CPU" ]; then
  echo "[rex-job] ${mem}G/${cpus}cpu exceeds the whole budget (${BUDGET_MEM}G/${BUDGET_CPU}cpu); split the job." >&2
  exec bash
fi

booked() {  # sum budgets of live jobs, dropping stale entries
  used_m=0 used_c=0
  for f in "$L"/running/*; do
    [ -e "$f" ] || continue
    read -r m c p _ < "$f"
    if kill -0 "$p" 2>/dev/null; then used_m=$((used_m + m)) used_c=$((used_c + c)); else rm -f "$f"; fi
  done
}

queued=0
while :; do
  exec 9>"$L/lock"; flock 9
  booked
  avail=$(awk '/MemAvailable/{print int($2/1048576)}' /proc/meminfo)
  if [ $((used_m + mem)) -le "$BUDGET_MEM" ] && [ $((used_c + cpus)) -le "$BUDGET_CPU" ] && [ $((mem + 2)) -le "$avail" ]; then
    echo "$mem $cpus $$ $(date +%s) $PWD/logs/$job.log" > "$L/running/$label"
    exec 9>&-
    break
  fi
  exec 9>&-
  if [ $queued -eq 0 ]; then
    echo "[rex-job] QUEUED $(date +%T): needs ${mem}G/${cpus}cpu; booked ${used_m}/${BUDGET_MEM}G ${used_c}/${BUDGET_CPU}cpu; MemAvailable ${avail}G. Starts when room frees up."
    queued=1
  fi
  sleep 30
done
[ $queued -eq 1 ] && echo "[rex-job] started $(date +%T)"

export OMP_NUM_THREADS=$cpus MKL_NUM_THREADS=$cpus OPENBLAS_NUM_THREADS=$cpus NUMEXPR_MAX_THREADS=$cpus \
  POLARS_MAX_THREADS=$cpus JULIA_NUM_THREADS=$cpus REX_JOB_CPUS=$cpus REX_JOB_MEM_GB=$mem
export -p > "logs/.$job.env"   # sudo resets the environment; the scope re-sources it
sudo -n systemd-run --quiet --scope --slice="user-$(id -u).slice" --uid="$(id -u)" --gid="$(id -g)" \
  -p MemoryMax="${mem}G" -p MemorySwapMax=0 -p CPUQuota="$((cpus * 100))%" \
  -- bash -c 'cd "$1" && . "logs/.$2.env" && exec bash "logs/$2.cmd"' _ "$PWD" "$job" 2>&1 | tee "logs/$job.log"
rc=$?
rm -f "$L/running/$label" "logs/.$job.env"
echo "JOB_DONE rc=$rc" >> "logs/$job.log"
if [ $rc -eq 0 ]; then rex session kill "$label"; fi
echo
if [ $rc -eq 137 ]; then
  echo "job killed (rc=137): most likely it exceeded its --mem ${mem}G budget. Measure peak memory on a small shard" \
    "(/usr/bin/time -v ... | grep Maximum), then relaunch with a larger --mem or fewer workers."
fi
echo "job failed (rc=$rc); tab kept for inspection. Close it with: rex-close -S antoine.carnec@worker-bee $label"
exec bash
