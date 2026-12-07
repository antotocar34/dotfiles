#!/usr/bin/env bash
# Resume worker-bee if it's asleep (wb-idle-check.sh suspends it when idle). Runs from an ssh
# `Match originalhost worker-bee exec` line before every ssh/rsync/scp to worker-bee, so it
# must be fast when the VM is up (one 1 s port probe) and never fail the connection: it
# always exits 0. Doesn't wake when WB_NO_WAKE is set (dashboards, master.py) or when the
# caller is the Rex app's reconnect tunnel, which retries forever and would keep it awake.
# Usage: wb-ensure-up [--quiet]
quiet=${1:-}
[ -n "${WB_NO_WAKE:-}" ] && exit 0
ip=10.160.145.5 vm=worker-bee zone=europe-west1-d project=king-antoine-test-sandbox
/usr/bin/nc -z -G 1 "$ip" 22 2>/dev/null && exit 0

p=$PPID
for _ in 1 2 3 4 5; do
  case "$(/bin/ps -o command= -p "$p" 2>/dev/null)" in *" __internal ssh-tunnel "*|*StreamLocalBindUnlink*/rex/server.sock*) exit 0 ;; esac
  p=$(/bin/ps -o ppid= -p "$p" 2>/dev/null | tr -d ' ')
  [ -n "$p" ] && [ "$p" -gt 1 ] || break
done

# Port closed: asleep, or just off VPN. A recent RUNNING answer means the latter; skip gcloud.
stamp=${TMPDIR:-/tmp}/wb-running-stamp
[ -n "$(find "$stamp" -mmin -2 2>/dev/null)" ] && exit 0
export PATH=$PATH:$HOME/.nix-profile/bin:/etc/profiles/per-user/$USER/bin:/opt/homebrew/bin
g() { gcloud compute instances "$@" "$vm" --zone "$zone" --project "$project" --quiet; }
say() { [ "$quiet" = --quiet ] || echo "wb-ensure-up: $*" >&2; }

lock=${TMPDIR:-/tmp}/wb-wake.lock
if ! mkdir "$lock" 2>/dev/null; then
  # Someone else is waking it; wait for them (or break a stale lock).
  if [ -n "$(find "$lock" -maxdepth 0 -mmin +4 2>/dev/null)" ]; then rmdir "$lock" 2>/dev/null; mkdir "$lock" 2>/dev/null || exit 0
  else
    for _ in $(seq 90); do [ -d "$lock" ] || exit 0; sleep 2; done
    exit 0
  fi
fi
trap 'rmdir "$lock" 2>/dev/null' EXIT

t0=$(date +%s)
while :; do
  status=$(g describe --format='value(status)' 2>/dev/null)
  case $status in
    RUNNING) break ;;
    SUSPENDED) say "worker-bee is asleep; resuming it (~30-60 s)..."; g resume >/dev/null 2>&1 ;;
    TERMINATED|STOPPED) say "worker-bee is stopped; starting it (~60 s)..."; g start --async >/dev/null 2>&1 ;;
    SUSPENDING|STOPPING|PROVISIONING|STAGING|REPAIRING) ;;
    *) say "can't read worker-bee status (gcloud: '$status'); connecting anyway"; exit 0 ;;
  esac
  (( $(date +%s) - t0 > 240 )) && { say "gave up waiting for worker-bee ($status)"; exit 0; }
  sleep 3
done
touch "$stamp"
# RUNNING: wait for sshd, unless we're off VPN (then the port never opens).
if (( $(date +%s) - t0 > 2 )); then
  for _ in $(seq 60); do /usr/bin/nc -z -G 1 "$ip" 22 2>/dev/null && {
    # Restart its idle clock (the guest clock may still be catching up after resume).
    WB_NO_WAKE=1 /usr/bin/ssh -o BatchMode=yes -o ConnectTimeout=5 "$vm" 'mkdir -p ~/.wb-sleep && touch ~/.wb-sleep/woken' </dev/null >/dev/null 2>&1
    say "worker-bee is up"; exit 0; }; sleep 1; done
fi
exit 0
