#!/usr/bin/env bash
# rex-job on worker-bee (the laptop's rex-job forwards here over ssh). Runs a job in the
# background through rex-job-runner.sh: no Rex tab; watch it in the ⌃⌘J board (click to open
# its log). RUNNER is substituted by server.nix.
# PROJECT is a path under ~ (e.g. work/novelty_effect); the job is named <basename PROJECT>-<JOB>.
set -euo pipefail
RUNNER=@runner@
usage() {
  echo "usage: rex-job --mem GB --cpus N --context TEXT PROJECT JOB -- COMMAND..." >&2
  echo "  runs COMMAND in ~/PROJECT on worker-bee, capped at GB memory / N CPUs; log ~/PROJECT/logs/JOB.log" >&2
  echo "  --context: what this job is and why (who asked, what it produces, rough runtime); printed at the top of the log" >&2
  echo "  queues while the VM's 26G/30cpu budget is booked; check with: rex-job --status" >&2
  echo "  cancel (releases the booking, kills all its workers): rex-job --cancel LABEL" >&2
  echo "  wait for it (prints the log tail; safe to run as an agent's async waiter): rex-job --wait PROJECT JOB" >&2
  exit 2
}
from=""
if [ "${1:-}" = "--from" ]; then from=$2; shift 2; fi   # set by the laptop wrapper
# --poll PROJECT JOB: one check. Prints DONE + log tail, RUNNING (queued or running) or GONE
# (no runner and no JOB_DONE: never started, or died). The laptop's --wait loops over this.
if [ "${1:-}" = "--poll" ] || [ "${1:-}" = "--wait" ]; then
  mode=$1 proj=${2:?usage: rex-job $1 PROJECT JOB} job=${3:?usage: rex-job $1 PROJECT JOB}
  proj=${proj%/} proj=${proj#\~/} proj=${proj#"$HOME"/}
  label="$(basename "$proj")-$job" log="$HOME/$proj/logs/$job.log" gone=0
  while :; do
    if grep -q '^JOB_DONE' "$log" 2>/dev/null; then echo DONE; tail -n 5 "$log"; exit 0
    elif pgrep -f -- "/\.rex-job/runner\.sh $label " >/dev/null; then state=RUNNING gone=0
    else state=GONE gone=$((gone + 1))
    fi
    [ "$mode" = --poll ] && { echo "$state"; exit 0; }
    # GONE twice in a row (runner gone, no JOB_DONE written): stop instead of waiting forever.
    [ "$gone" -ge 2 ] && { echo "rex-job: $label is not queued or running and $log has no JOB_DONE" >&2; tail -n 5 "$log" 2>/dev/null; exit 3; }
    sleep 30
  done
fi
if [ "${1:-}" = "--status" ]; then
  echo "MEM_G CPUS PID STARTED STATE LOG"
  for f in ~/.rex-job/running/*; do
    [ -e "$f" ] || continue
    read -r m c p t l < "$f"; kill -0 "$p" 2>/dev/null || continue
    lab=$(basename "$f") state=running
    cg=$(systemctl show -p ControlGroup --value "rexjob-$lab.scope" 2>/dev/null)
    if [ -n "$cg" ] && [ -r "/sys/fs/cgroup/systemd$cg/cgroup.procs" ]; then
      for q in $(cat "/sys/fs/cgroup/systemd$cg/cgroup.procs"); do
        [ "$(awk '{print $3}' "/proc/$q/stat" 2>/dev/null)" = T ] && { state="PAUSED(SIGSTOP)-holds-booking"; break; }
      done
    fi
    echo "$m $c $p $(date -d @"$t" +%H:%M) $state $l"
  done
  now=$(date +%s)
  pgrep -f -- '/\.rex-job/runner\.sh ' | while read -r p; do
    lab=$(tr '\0' ' ' < "/proc/$p/cmdline" | awk '{print $3}')
    [ -e ~/.rex-job/running/"$lab" ] && continue
    age=$(( (now - $(stat -c %Y "/proc/$p")) / 60 ))
    echo "QUEUED ${age}min $lab$([ "$age" -ge 30 ] && echo '  <- waiting >30 min: check bookings')"
  done
  free -g | head -2
  exit 0
fi
if [ "${1:-}" = "--cancel" ]; then
  lab=${2:?usage: rex-job --cancel LABEL   (LABEL = <basename project>-<job>, see --status)}
  case "$lab" in *[!A-Za-z0-9._-]*) echo "rex-job: bad label" >&2; exit 2;; esac
  if systemctl is-active --quiet "rexjob-$lab.scope"; then
    sudo -n systemctl kill -s CONT "rexjob-$lab.scope" 2>/dev/null || true  # stopped processes ignore TERM
    sudo -n systemctl stop "rexjob-$lab.scope" && echo "cancelled running job $lab (booking released)"
  elif p=$(pgrep -f -- "/\.rex-job/runner\.sh $lab "); then
    jl="$(readlink "/proc/$p/cwd")/logs/$(tr '\0' ' ' < "/proc/$p/cmdline" | awk '{print $6}').log"
    kill $p && echo "JOB_DONE rc=130 (cancelled while queued)" >> "$jl" && echo "cancelled queued job $lab"
  else
    echo "rex-job: no queued or running job $lab" >&2; exit 1
  fi
  exit 0
fi
mem="" cpus="" ctx=""
while [ $# -gt 0 ]; do
  case "$1" in
    --mem) mem=$2; shift 2 ;;
    --cpus) cpus=$2; shift 2 ;;
    --context) ctx=$2; shift 2 ;;
    --from) from=$2; shift 2 ;;  # set by the laptop wrapper
    -*) usage ;;
    *) break ;;
  esac
done
[ -n "$mem" ] && [ -n "$cpus" ] || { echo "rex-job: --mem and --cpus are required (estimate them with a small pilot run)" >&2; usage; }
[ -n "$ctx" ] || { echo "rex-job: --context is required: one or two sentences on what this job is for" >&2; usage; }
case "$mem$cpus" in *[!0-9]*) echo "rex-job: --mem and --cpus take whole numbers" >&2; exit 2 ;; esac
[ $# -ge 4 ] && [ "$3" = "--" ] || usage
proj=${1%/} job=$2; shift 3
label="$(basename "$proj")-$job"
case "$label$job" in *[!A-Za-z0-9._-]*) echo "rex-job: use only [A-Za-z0-9._-] in JOB and the project name" >&2; exit 2;; esac
if pgrep -f -- "/\.rex-job/runner\.sh $label " >/dev/null; then
  echo "rex-job: job $label is already queued or running; pick another JOB name" >&2; exit 1
fi
mkdir -p ~/.rex-job "$HOME/$proj/logs"
cp "$RUNNER" ~/.rex-job/runner.sh.new && mv ~/.rex-job/runner.sh.new ~/.rex-job/runner.sh  # rename: running runners keep the old file
dir=$(cd "$HOME/$proj" && pwd)
[ -f "$dir/logs/$job.log" ] && mv "$dir/logs/$job.log" "$dir/logs/$job.prev.log"
printf '%s\n' "$*" > "$dir/logs/$job.cmd"
{
  printf 'context: %s\n' "$ctx"
  printf 'from:    %s\n' "${from:-worker-bee:${PWD/#$HOME/\~}}"
} > "$dir/logs/$job.context"
cd "$dir"
setsid nohup bash "$HOME/.rex-job/runner.sh" "$label" "$mem" "$cpus" "$job" > /dev/null 2>&1 < /dev/null &
echo "started $label on worker-bee (budget ${mem}G/${cpus}cpu; queues if the VM is fully booked); log: $dir/logs/$job.log"
echo "watch it in the ⌃⌘J job board (click the job to open its log)"
