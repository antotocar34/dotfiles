#!/usr/bin/env bash
# rex-job on worker-bee itself: same interface and runner as the laptop's rex-job (macbookpro.nix),
# for agents that run on the VM. RUNNER is substituted by server.nix.
# PROJECT is a path under ~ (e.g. work/novelty_effect); the tab is named <basename PROJECT>-<JOB>.
set -euo pipefail
RUNNER=@runner@
usage() {
  echo "usage: rex-job --mem GB --cpus N PROJECT JOB -- COMMAND..." >&2
  echo "  runs COMMAND in ~/PROJECT, capped at GB memory / N CPUs; log ~/PROJECT/logs/JOB.log" >&2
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
mem="" cpus=""
while [ $# -gt 0 ]; do
  case "$1" in
    --mem) mem=$2; shift 2 ;;
    --cpus) cpus=$2; shift 2 ;;
    -*) usage ;;
    *) break ;;
  esac
done
[ -n "$mem" ] && [ -n "$cpus" ] || { echo "rex-job: --mem and --cpus are required (estimate them with a small pilot run)" >&2; usage; }
case "$mem$cpus" in *[!0-9]*) echo "rex-job: --mem and --cpus take whole numbers" >&2; exit 2 ;; esac
[ $# -ge 4 ] && [ "$3" = "--" ] || usage
proj=${1%/} job=$2; shift 3
label="$(basename "$proj")-$job"
case "$label$job" in *[!A-Za-z0-9._-]*) echo "rex-job: use only [A-Za-z0-9._-] in JOB and the project name" >&2; exit 2;; esac
if rex ls | awk 'NR>1{print $1}' | grep -qxF "$label"; then
  echo "rex-job: a tab named $label already exists; pick another JOB name" >&2; exit 1
fi
mkdir -p ~/.rex-job "$HOME/$proj/logs"
install -m 644 "$RUNNER" ~/.rex-job/runner.sh
dir=$(cd "$HOME/$proj" && pwd)
printf '%s\n' "$*" > "$dir/logs/$job.cmd"
rex new "$label" -c "$dir" -- bash "$HOME/.rex-job/runner.sh" "$label" "$mem" "$cpus" "$job" >/dev/null
echo "started $label on worker-bee (budget ${mem}G/${cpus}cpu; queues if the VM is fully booked); log: $dir/logs/$job.log"
