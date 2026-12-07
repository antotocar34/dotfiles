#!/usr/bin/env bash
# Opens (or focuses) a tab for one rex-job in the local Rex session "jobs" and shows it in the app.
# Usage: rex-jobq-open LABEL LOG   (LOG is the path on worker-bee). Called by the ⌃⌘J board on click.
# JQ is substituted by macbookpro.nix.
set -euo pipefail
jq=@jq@
label=$1 log=$2
MAX_TABS=8

q=$(printf '%q' "$log")
remote="f=$q; [ -f \"\$f\" ] || { echo \"no log at \$f\"; exit 1; }
n=\$(wc -l < \"\$f\")
if [ \"\$n\" -gt 1000 ]; then
  sed -n '1,/^──── output ────/p' \"\$f\" | head -n 20
  echo \"… \$((n - 500)) earlier lines skipped (full log on worker-bee: \$f)\"
  exec tail -n 500 -F \"\$f\"
fi
exec tail -n +1 -F \"\$f\""
viewer=(env WB_NO_WAKE=1 /usr/bin/ssh -t -o BatchMode=yes -o ConnectTimeout=10 worker-bee "$remote")

sid=$(rex ls --json | $jq -r '.sessions[] | select(.label == "jobs") | .session_id' | head -n 1)
if [ -z "$sid" ]; then
  created=$(rex new jobs --window "$label" --keep-open --json -- "${viewer[@]}")
  sid=$(printf '%s' "$created" | $jq -er '.session_id')
fi
wins=$(rex window ls -s "$sid" --json)
win=$(printf '%s' "$wins" | $jq -r --arg l "$label" '.windows[] | select(.label == $l) | .window_id' | head -n 1)
if [ -z "$win" ]; then
  win=$(rex window new -s "$sid" "$label" --keep-open --json -- "${viewer[@]}" | $jq -er '.window_id')
  # Keep the jobs session small: close the oldest log tabs beyond MAX_TABS.
  printf '%s' "$wins" | $jq -r --argjson k $((MAX_TABS - 1)) '.windows | .[0:(length - $k)][].window_id' |
    while read -r old; do rex window close -s "$sid" "$old" >/dev/null 2>&1 || true; done
fi
rex window focus -s "$sid" "$win" >/dev/null 2>&1 || true

client=$(rex client ls ${REX_BLOCK:+-s "$REX_BLOCK"} --json | $jq -r '[.clients[] | select(.info.kind == "app")][0].client_id // empty')
[ -n "$client" ] || client=$(rex client ls --json | $jq -r '[.clients[] | select(.info.kind == "app")][0].client_id // empty')
[ -n "$client" ] && rex -C "$client" do session.select session_id="$sid" window_id="$win" >/dev/null
