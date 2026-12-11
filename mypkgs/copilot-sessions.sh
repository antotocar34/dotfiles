# Save the currently open Copilot CLI sessions and reopen them later (e.g. after a reboot).
#   copilot-sessions save      # record open sessions and their running subagents
#   copilot-sessions list      # show what's saved
#   copilot-sessions restore   # reopen each saved session (and each interrupted subagent) as a tab
#                              # of a Rex session named "copilot" (tmux if rex isn't installed)
#
# Subagents die with the copilot process and can't be resumed natively. On restore, each subagent
# that was running at save time is rebuilt from the parent's events.jsonl into a standalone session
# (via `copilot sessions import`) and told to continue and write its final report to a file.

STATE_DIR="${COPILOT_STATE_DIR:-$HOME/.copilot/session-state}"
SAVE_FILE="${COPILOT_SAVE_FILE:-$HOME/.copilot/saved-open-sessions.tsv}"
SUBAGENT_FILE="${SAVE_FILE%.tsv}-subagents.tsv"
REPORT_DIR="${COPILOT_REPORT_DIR:-$HOME/.copilot/resurrected-subagents}"
EXPORTER="@SUBAGENT_EXPORT@"
[ -f "$EXPORTER" ] || EXPORTER="$(dirname "$0")/copilot-subagent-export.py"

field() { sed -n "s/^$1: //p" "$2" | head -1; }

in_use() { # session id -> true if a live copilot process holds it
  local lock
  for lock in "$STATE_DIR/$1"/inuse.*.lock; do
    [ -e "$lock" ] || continue
    kill -0 "$(basename "$lock" | sed -E 's/inuse\.([0-9]+)\.lock/\1/')" 2>/dev/null && return 0
  done
  return 1
}

save() {
  local tmp lock pid dir yaml id cwd name aid aname
  tmp=$(mktemp)
  for lock in "$STATE_DIR"/*/inuse.*.lock; do
    [ -e "$lock" ] || continue
    pid=$(basename "$lock" | sed -E 's/inuse\.([0-9]+)\.lock/\1/')
    kill -0 "$pid" 2>/dev/null || continue
    dir=$(dirname "$lock")
    yaml="$dir/workspace.yaml"
    [ -f "$yaml" ] || continue
    printf '%s\t%s\t%s\n' "$(field id "$yaml")" "$(field cwd "$yaml")" "$(field name "$yaml")" >>"$tmp"
  done
  sort -u "$tmp" >"$SAVE_FILE"
  rm -f "$tmp"

  : >"$SUBAGENT_FILE"
  while IFS=$'\t' read -r id cwd name; do
    [ -f "$STATE_DIR/$id/events.jsonl" ] || continue
    while IFS=$'\t' read -r aid aname; do
      printf '%s\t%s\t%s\n' "$id" "$aid" "$aname" >>"$SUBAGENT_FILE"
    done < <(python3 "$EXPORTER" open "$STATE_DIR/$id/events.jsonl")
  done <"$SAVE_FILE"

  echo "Saved $(wc -l <"$SAVE_FILE" | tr -d ' ') open session(s) and $(wc -l <"$SUBAGENT_FILE" | tr -d ' ') running subagent(s)."
  list
}

list() {
  [ -s "$SAVE_FILE" ] || { echo "No saved sessions."; return; }
  local id cwd name subs
  while IFS=$'\t' read -r id cwd name; do
    printf '  %s  %-45s %s\n' "${id:0:8}" "$cwd" "$name"
    subs=$(awk -F'\t' -v s="$id" '$1==s {print $3}' "$SUBAGENT_FILE" 2>/dev/null | paste -sd, - || true)
    [ -z "$subs" ] || printf '            subagents: %s\n' "$subs"
  done <"$SAVE_FILE"
}

TITLES=() CWDS=() CMDS=()
add_tab() { # title cwd command
  TITLES+=("$1") CWDS+=("$2") CMDS+=("$3")
}

launch_tmux() {
  local sh="${SHELL:-/bin/zsh}" name="copilot" i=1 n
  while tmux has-session -t "=$name" 2>/dev/null; do i=$((i + 1)); name="copilot-$i"; done
  for n in "${!TITLES[@]}"; do
    if [ "$n" -eq 0 ]; then
      tmux new-session -d -s "$name" -n "${TITLES[n]}" -c "${CWDS[n]}" "$sh" -lic "${CMDS[n]}; exec $sh -l"
    else
      tmux new-window -t "=$name:" -n "${TITLES[n]}" -c "${CWDS[n]}" "$sh" -lic "${CMDS[n]}; exec $sh -l"
    fi
  done
  tmux select-window -t "=$name:^"
  echo "Restored ${#TITLES[@]} window(s) in tmux session '$name'."
  if [ -n "${TMUX:-}" ]; then
    tmux switch-client -t "=$name"
  elif [ -t 0 ] && [ -t 1 ]; then
    exec tmux attach -t "=$name"
  else
    echo "Attach with: tmux attach -t $name"
  fi
}

launch_rex() {
  local sh="${SHELL:-/bin/zsh}" name="copilot" i=1 n sid labels
  labels=$(rex ls --json | python3 -c 'import json,sys; print("\n".join(s.get("label") or "" for s in json.load(sys.stdin)["sessions"]))')
  while grep -qxF "$name" <<<"$labels"; do i=$((i + 1)); name="copilot-$i"; done
  for n in "${!TITLES[@]}"; do
    if [ "$n" -eq 0 ]; then
      sid=$(rex new "$name" -c "${CWDS[n]}" --window "${TITLES[n]}" --json --shell=none -- \
        "$sh" -lic "${CMDS[n]}; exec $sh -l" | python3 -c 'import json,sys; print(json.load(sys.stdin)["session_id"])')
    else
      rex window new -s "$sid" "${TITLES[n]}" -c "${CWDS[n]}" --focus=false --json --shell=none -- \
        "$sh" -lic "${CMDS[n]}; exec $sh -l" >/dev/null
    fi
  done
  echo "Restored ${#TITLES[@]} tab(s) in Rex session '$name'."
}

restore() {
  [ -s "$SAVE_FILE" ] || { echo "No saved sessions in $SAVE_FILE"; exit 1; }
  local dry="${1:-}" n id cwd name aids export_dir path aname new_id report parent_prompt n_subs=0
  mkdir -p "$REPORT_DIR"
  while IFS=$'\t' read -r id cwd name; do
    if in_use "$id"; then
      echo "Skipping ${name:-${id:0:8}}: already open."
      continue
    fi
    [ -d "$cwd" ] || cwd="$HOME"
    parent_prompt=""
    # shellcheck disable=SC2207
    aids=($(awk -F'\t' -v s="$id" '$1==s {print $2}' "$SUBAGENT_FILE" 2>/dev/null || true))
    if [ "${#aids[@]}" -gt 0 ]; then
      export_dir=$(mktemp -d)
      while IFS=$'\t' read -r path aname _; do
        if [ "$dry" = "--dry-run" ]; then
          new_id="<imported-${aname}>"
        else
          new_id=$(cd "$cwd" && copilot sessions import --output json --working-directory "$cwd" \
            --name "[resumed] $aname" "$path" | sed -nE 's/.*"sessionId":"([^"]+)".*/\1/p')
          [ -n "$new_id" ] || { echo "Failed to import subagent $aname" >&2; continue; }
        fi
        report="$REPORT_DIR/${id:0:8}-$aname.md"
        add_tab "↻ $aname" "$cwd" "copilot --resume $new_id -i \"The CLI restarted and interrupted you mid-task; any tool call marked Interrupted did not finish. Check what already reached disk, then continue your original task. When done, write your final report (what you would have returned to your parent agent) to $report.\""
        parent_prompt+="$aname -> $report; "
        n_subs=$((n_subs + 1))
      done < <(python3 "$EXPORTER" export "$STATE_DIR/$id/events.jsonl" "$export_dir" "${aids[@]}")
      rm -rf "$export_dir"
    fi
    if [ -n "$parent_prompt" ]; then
      add_tab "${name:-${id:0:8}}" "$cwd" "copilot --resume $id -i \"The CLI restarted. Your background subagents were killed but have been resumed as separate sessions in other tabs; do NOT relaunch them. Each will write its final report to: ${parent_prompt}Wait for those files before using their results.\""
    else
      add_tab "${name:-${id:0:8}}" "$cwd" "copilot --resume $id"
    fi
  done <"$SAVE_FILE"
  if [ "$dry" = "--dry-run" ]; then
    for n in "${!TITLES[@]}"; do printf '[%s] (%s)\n  %s\n' "${TITLES[n]}" "${CWDS[n]}" "${CMDS[n]}"; done
    return
  fi
  echo "Resurrected $n_subs subagent(s)."
  # Archive the save so the same subagents aren't resurrected twice.
  local stamp
  stamp=$(date +%Y%m%d-%H%M%S)
  mv "$SAVE_FILE" "$SAVE_FILE.restored-$stamp"
  [ ! -f "$SUBAGENT_FILE" ] || mv "$SUBAGENT_FILE" "$SUBAGENT_FILE.restored-$stamp"
  if [ "${#TITLES[@]}" -eq 0 ]; then echo "Nothing to restore: every saved session is already open."; return; fi
  if command -v rex >/dev/null; then launch_rex; else launch_tmux; fi
}

case "${1:-}" in
  save) save ;;
  list) list ;;
  restore) shift; restore "$@" ;;
  *) echo "Usage: $(basename "$0") {save|list|restore [--dry-run]}"; exit 1 ;;
esac
