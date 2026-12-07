#!/usr/bin/env bash
# worker-bee auto-sleep. Runs every 5 min (systemd user timer, server.nix). Suspends this VM
# once nothing has been busy for 30 min out of hours (weekends, before 08:00 / after 19:00
# Europe/London) or 2 h in work hours. The laptop resumes it on the next ssh (wb-ensure-up).
#
# Busy = any rex-job booking or runner, load1 > 1.5, rsync/scp running, a Copilot session
# wrote events in the last 6 min, keyboard input on any pty in the last 6 min, or
# ~/.stay-awake holds a future epoch (wb-awake). ssh logins alone don't count: dashboards
# and the Rex tunnel connect all the time.
#
# Files in ~/.wb-sleep: status (one line, read by the ⌃⌘J board), log, last_busy;
# `dry-run` = decide and log but never suspend; `disabled` = do nothing.
set -u
export PATH=/snap/bin:/usr/bin:/bin:$PATH
S=$HOME/.wb-sleep
mkdir -p "$S"
[ -e "$S/disabled" ] && { echo "disabled $(date +%s)" > "$S/status"; exit 0; }
now=$(date +%s)
log() { echo "$(date -Is) $*" >> "$S/log"; }

# A gap since the last run means we just booted or resumed: restart the idle clock.
last_check=$(cat "$S/last_check" 2>/dev/null || echo 0)
echo "$now" > "$S/last_check"
if (( now - last_check > 900 )); then
  echo "$now" > "$S/last_busy"
  log "woke (no check for $(( (now - last_check) / 60 )) min)"
fi

busy=()
[ -e "$S/woken" ] && { rm -f "$S/woken"; busy+=(just-woken); log "woken by laptop"; }
for f in "$HOME"/.rex-job/running/*; do [ -e "$f" ] && { busy+=(rex-job); break; }; done
pgrep -f '\.rex-job/runner\.sh' >/dev/null && [[ " ${busy[*]} " != *" rex-job "* ]] && busy+=(rex-job)
awk '{exit !($1 > 1.5)}' /proc/loadavg && busy+=("load $(cut -d' ' -f1 /proc/loadavg)")
pgrep -x 'rsync|scp|sftp-server' >/dev/null && busy+=(transfer)
[ -n "$(find "$HOME/.copilot/session-state" -maxdepth 2 -name events.jsonl -mmin -6 2>/dev/null | head -1)" ] && busy+=(copilot)
newest_tty=$(stat -c %X /dev/pts/[0-9]* 2>/dev/null | sort -n | tail -1)
(( now - ${newest_tty:-0} < 360 )) && busy+=(typing)
stay=$(cat "$HOME/.stay-awake" 2>/dev/null || echo 0)
[[ $stay =~ ^[0-9]+$ ]] && (( stay > now )) && busy+=("wb-awake until $(TZ=Europe/London date -d "@$stay" +%a\ %H:%M)")

hhmm=$(TZ=Europe/London date +%H%M) dow=$(TZ=Europe/London date +%u)
if (( dow <= 5 && 10#$hhmm >= 800 && 10#$hhmm < 1900 )); then limit=7200; else limit=1800; fi

if (( ${#busy[@]} )); then
  echo "$now" > "$S/last_busy"
  echo "busy $now $limit ${busy[*]}" > "$S/status"
  exit 0
fi
last_busy=$(cat "$S/last_busy" 2>/dev/null || echo "$now")
idle=$(( now - last_busy ))
echo "idle $now $limit $idle" > "$S/status"
(( idle < limit )) && exit 0

if [ -e "$S/dry-run" ]; then
  log "dry-run: would suspend (idle $((idle / 60)) min, limit $((limit / 60)))"
  exit 0
fi
# Don't fire twice while a suspend is in flight.
[ -n "$(find "$S" -maxdepth 1 -name suspending -mmin -10)" ] && exit 0
touch "$S/suspending"
md() { curl -sf -H Metadata-Flavor:Google "http://metadata.google.internal/computeMetadata/v1/$1"; }
name=$(md instance/name) zone=$(md instance/zone) project=$(md project/project-id)
zone=${zone##*/}
log "idle $((idle / 60)) min (limit $((limit / 60))): suspending $name"
echo "suspending $now $limit $idle" > "$S/status"
if ! gcloud compute instances suspend "$name" --zone "$zone" --project "$project" --async --quiet >> "$S/log" 2>&1; then
  log "suspend failed; powering off instead"
  sudo -n poweroff
fi
