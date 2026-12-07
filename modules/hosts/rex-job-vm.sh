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
  exit 2
}
if [ "${1:-}" = "--status" ]; then
  echo "MEM_G CPUS PID STARTED LOG"
  for f in ~/.rex-job/running/*; do
    [ -e "$f" ] && { read -r m c p t l < "$f"; kill -0 "$p" 2>/dev/null && echo "$m $c $p $(date -d @"$t" +%H:%M) $l"; }
  done
  free -g | head -2
  exit 0
fi
mem="" cpus="" ctx="" from=""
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
