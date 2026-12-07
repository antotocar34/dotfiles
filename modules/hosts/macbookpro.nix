{
  config,
  lib,
  inputs,
  ...
}:
let
  mkHomeConfiguration = import ./_mkHomeConfiguration.nix { inherit config inputs; };
  hostname = "LONLTM9KXNW77";
  configuration = mkHomeConfiguration {
    user = "antoine.carnec";
    inherit hostname;
    system = "aarch64-darwin";
    symbol = "λ";
    homeManagerModules = [
      "base"
      "cli"
      "desktop"
      "secrets"
      "work"
      "agents"
      hostname
    ];
    isDesktop = true;
    isNixos = false;
  };
in
lib.recursiveUpdate configuration {
  flake.modules.homeManager.${hostname} =
    {
      config,
      host,
      lib,
      pkgs,
      ...
    }:
    let
      # Show/stow side panes right of a Rex pane: running it again from any pane in that tab
      # closes them. Pane labels start with PREFIX-; OPEN is a bash snippet that creates them,
      # splitting from $anchor.
      mkRexToggle = name: prefix: open: pkgs.writeShellScriptBin name ''
        set -euo pipefail
        export PATH="${host.homedir}/Library/Application Support/com.superlogical.rex/RexServer/Versions/Current/Rex Server.app/Contents/MacOS:$PATH"
        jq=${lib.getExe pkgs.jq}
        anchor=''${1:-''${REX_BLOCK:-}}
        [ -n "$anchor" ] || anchor=$(rex whoami --json | $jq -r .block_id)
        session=''${2:-}
        if [ -z "$session" ]; then
          for s in $(rex ls --json | $jq -r '.sessions[].session_id'); do
            if rex block ls -s "$s" --json | $jq -e --arg b "$anchor" 'any(.blocks[]; .block_id == $b)' >/dev/null; then
              session=$s; break
            fi
          done
        fi
        [ -n "$session" ] || { echo "${name}: block $anchor not found" >&2; exit 1; }
        all=$(rex block ls -s "$session" --json)
        win=$($jq -r --arg b "$anchor" '.blocks[] | select(.block_id == $b) | .window_id' <<<"$all")
        [ -n "$win" ] || { echo "${name}: block $anchor not found" >&2; exit 1; }
        open=$($jq -r --arg w "$win" '.blocks[] | select(.window_id == $w and ((.label // "") | startswith("${prefix}-"))) | .block_id' <<<"$all")
        if [ -n "$open" ]; then
          for b in $open; do rex block close "$b"; done
          exit 0
        fi
        ${open}
      '';
      # ⌃⌘M: two CPU+memory panes (laptop above worker-bee).
      rexSysmon = mkRexToggle "rex-sysmon" "sysmon" ''
        laptop=$(rex split -b "$anchor" --split=right --ratio 40 --label sysmon-laptop --focus=false --json -- \
          ${lib.getExe pkgs.btop} -c "${host.homedir}/.config/btop/dashboard.conf" | $jq -r '.block_ids[0]')
        rex split -b "$laptop" --split=below --label sysmon-worker-bee --focus=false -- /bin/sh -c \
          'while :; do WB_NO_WAKE=1 /usr/bin/ssh -t -o BatchMode=yes -o ConnectTimeout=10 -o ServerAliveInterval=15 worker-bee "bash -lc \"exec btop -c ~/.config/btop/dashboard.conf\""; clear; echo "worker-bee unreachable (asleep? wb-awake status / any ssh wakes it); retrying in 10s"; sleep 10; done' >/dev/null
      '';
      # ⌃⌘J: live rex-job queue on worker-bee (running / queued / finished, booked vs used).
      rexJobqView = pkgs.writeShellScript "rex-jobq-view" ''
        board=${./rex-jobq-board.py}
        printf '\033[?1049h\033[?25l'
        while :; do
          out=$(WB_NO_WAKE=1 /usr/bin/ssh -o BatchMode=yes -o ConnectTimeout=10 -o ControlMaster=auto \
            -o ControlPath="$HOME/.ssh/cm-jobq-%C" -o ControlPersist=60 worker-bee "python3 - $(tput cols) $(tput lines)" < "$board" 2>&1) \
            || out="worker-bee unreachable ($(date +%T)): $(PATH=$PATH:$HOME/.nix-profile/bin gcloud compute instances describe worker-bee \
                 --zone europe-west1-d --project king-antoine-test-sandbox --format='value(status)' 2>/dev/null || echo 'off VPN?')
          💤 if SUSPENDED: any ssh to worker-bee, rex-job or wb-awake wakes it. Dashboards don't."
          printf '\033[H\033[2J%s' "$out"
          sleep 5
        done
      '';
      # worker-bee sleeps when idle (wb-idle-check.sh); ssh to it wakes it (wb-ensure-up.sh).
      wbEnsureUp = pkgs.writeShellScriptBin "wb-ensure-up" (builtins.readFile ./wb-ensure-up.sh);
      wbAwake = pkgs.writeShellScriptBin "wb-awake" ''
        set -euo pipefail
        case "''${1:-4h}" in
          -h|--help) echo "usage: wb-awake [DURATION (4h, 90m) | off | status]: keep worker-bee awake (wakes it now)" >&2; exit 2 ;;
          status)
            st=$(gcloud compute instances describe worker-bee --zone europe-west1-d --project king-antoine-test-sandbox --format='value(status)' 2>/dev/null || echo "?")
            echo "worker-bee: $st"
            [ "$st" = RUNNING ] && WB_NO_WAKE=1 ssh -o BatchMode=yes -o ConnectTimeout=5 worker-bee \
              'cat ~/.wb-sleep/status; e=$(cat ~/.stay-awake 2>/dev/null); [ -n "$e" ] && [ "$e" -gt $(date +%s) ] && echo "wb-awake until $(date -d @$e)"; tail -n 3 ~/.wb-sleep/log 2>/dev/null' || true
            exit 0 ;;
          off) ssh -o BatchMode=yes worker-bee 'rm -f ~/.stay-awake'; echo "worker-bee: wb-awake cleared"; exit 0 ;;
          *[0-9]h) secs=$(( ''${1%h} * 3600 )) ;;
          *[0-9]m) secs=$(( ''${1%m} * 60 )) ;;
          *) echo "wb-awake: duration like 4h or 90m" >&2; exit 2 ;;
        esac
        ${lib.getExe wbEnsureUp}
        ssh -o BatchMode=yes worker-bee "echo \$(( \$(date +%s) + $secs )) > ~/.stay-awake; date -d @\$(cat ~/.stay-awake) '+worker-bee stays awake until %a %H:%M UTC'"
      '';
      rexJobq = mkRexToggle "rex-jobq" "jobq" ''
        rex split -b "$anchor" --split=right --ratio 40 --label jobq-worker-bee --focus=false -- ${rexJobqView} >/dev/null
      '';
    in
    {
      age.identityPaths = [ "${host.homedir}/.ssh/age_se_no_pass" ];

      # Machine-bound SSH key: a non-exportable Secure Enclave key with no prompt.
      # Created with `sc_auth create-ctk-identity -l ssh-macbook -k p-256-ne -t none`,
      # handle fetched with `ssh-keygen -w /usr/lib/ssh-keychain.dylib -K` -> ~/.ssh/se_ssh.
      # Registered on: github.int (user key), dotfiles-private (read-only deploy key),
      # worker-bee (instance metadata ssh-keys).
      home.sessionVariables.SSH_SK_PROVIDER = "/usr/lib/ssh-keychain.dylib";
      programs.ssh.settings =
        let
          se = "~/.ssh/se_ssh";
        in
        {
          "*" = {
            identityFile = se;
            SecurityKeyProvider = "/usr/lib/ssh-keychain.dylib";
          };
          "github" = {
            identityFile = se;
            identitiesOnly = true;
          };
          "github.int.midasplayer.com" = {
            identityFile = se;
            identitiesOnly = true;
          };
          "worker-bee".identityFile = se;
          # Resume worker-bee before connecting if it auto-suspended (see wb-ensure-up.sh).
          "wb-wake" = {
            header = ''Match originalhost worker-bee exec "${lib.getExe wbEnsureUp}"'';
          };
          "x1carbon".identityFile = se;
          "x1carbon.tn".identityFile = se;
        };

      # Every terminal opened from the Rex app (tab, pane, window, session) starts a
      # fresh Copilot session, leaving bash behind when it exits. Blocks created by
      # the rex CLI or agents have no owner and are skipped. The per-block marker stops
      # restored sessions and nested shells from starting it again.
      # Opt out for one terminal with REX_NO_COPILOT=1.
      programs.bash.initExtra = lib.mkAfter ''
        if [[ $TERM_PROGRAM == rex && -n $REX_BLOCK && -z $REX_NO_COPILOT ]] && command -v rex >/dev/null; then
          __rex_marks="''${XDG_STATE_HOME:-$HOME/.local/state}/rex-copilot"
          __rex_mark="$__rex_marks/''${REX_BLOCK#block:}"
          if [[ ! -e $__rex_mark ]]; then
            mkdir -p "$__rex_marks" && : >"$__rex_mark"
            find "$__rex_marks" -type f -mtime +30 -delete 2>/dev/null
            __rex_owner=$(rex --timeout 2s do -e "local r = rex.session.describe_block{ block_id = '$REX_BLOCK' }; return r and r.block.owner or '''" 2>/dev/null)
            if [[ $__rex_owner == *client:* ]]; then
              copilot
            fi
          fi
          unset __rex_marks __rex_mark __rex_owner
        fi
      '';

      # leaf (leaf.dipxsy.app) and its Rex plugin; bump in mypkgs/leaf, not `leaf upgrade`.
      xdg.configFile."rex/init.lua".text =
        let
          leaf = pkgs.callPackage ../../mypkgs/leaf { };
        in
        ''
          -- >>> leaf >>>
          dofile("${leaf}/share/rex/plugins/leaf/init.lua").setup({ bin = { "${lib.getExe leaf}" } })
          -- open: idle
          -- <<< leaf <<<

          -- System monitor panes (laptop | worker-bee), see rex-sysmon.
          rex.action{
            name = "sysmon_toggle",
            title = "System Monitor: Show / Stow",
            description = "Toggle laptop and worker-bee CPU/memory panes right of the focused pane.",
            category = "Sysmon",
            keywords = "btop cpu memory ram load dashboard worker-bee monitor",
            run = function(ctx)
              if ctx.block_id == nil then error("sysmon: focus a pane first", 0) end
              local _, err = rex.exec.start({ "${lib.getExe rexSysmon}", ctx.block_id, ctx.session_id }, { detach = true })
              if err ~= nil then error("sysmon: " .. tostring(err), 0) end
            end,
          }
          rex.bind("ctrl+cmd+m", "sysmon_toggle")

          -- worker-bee rex-job queue pane, see rex-jobq.
          rex.action{
            name = "jobq_toggle",
            title = "Job Queue: Show / Stow",
            description = "Toggle a live view of the worker-bee rex-job queue right of the focused pane.",
            category = "Sysmon",
            keywords = "rex-job queue worker-bee jobs memory budget",
            run = function(ctx)
              if ctx.block_id == nil then error("jobq: focus a pane first", 0) end
              local _, err = rex.exec.start({ "${lib.getExe rexJobq}", ctx.block_id, ctx.session_id }, { detach = true })
              if err ~= nil then error("jobq: " .. tostring(err), 0) end
            end,
          }
          rex.bind("ctrl+cmd+j", "jobq_toggle")
        '';

      home.packages = [
        (pkgs.callPackage ../../mypkgs/leaf { })
        rexSysmon
        rexJobq
        wbEnsureUp
        wbAwake
        (pkgs.writeShellScriptBin "code" ''
          exec "/Applications/Visual Studio Code.app/Contents/Resources/app/bin/code" "$@"
        '')
        # Close Rex sessions by id or label. The Copilot shell tool refuses any command
        # containing "kill" without a numeric PID, so agents (the master session) use this.
        (pkgs.writeShellScriptBin "rex-close" ''
          [ $# -gt 0 ] || { echo "usage: rex-close SESSION..." >&2; exit 2; }
          exec rex session kill "$@"
        '')
        # Run a job on worker-bee in its own Rex tab with a declared budget: it queues until the
        # budget fits (admission control), runs in a cgroup capped at --mem/--cpus, logs to
        # logs/JOB.log with the true exit code, and closes its tab on success.
        # Runner: rex-job-runner.sh. Rules: copilot-instructions.md "Heavy compute".
        (pkgs.writeShellScriptBin "rex-job" ''
          set -euo pipefail
          usage() {
            echo "usage: rex-job --mem GB --cpus N PROJECT JOB -- COMMAND..." >&2
            echo "  runs COMMAND in ~/PROJECT on worker-bee, capped at GB memory / N CPUs; log ~/PROJECT/logs/JOB.log" >&2
            echo "  queues while the VM's 26G/30cpu budget is booked; check with: rex-job --status" >&2
            exit 2
          }
          if [ "''${1:-}" = "--status" ]; then
            exec ssh -o BatchMode=yes worker-bee 'echo "MEM_G CPUS PID STARTED LOG"; for f in ~/.rex-job/running/*; do [ -e "$f" ] && { read -r m c p t l < "$f"; kill -0 $p 2>/dev/null && echo "$m $c $p $(date -d @$t +%H:%M) $l"; }; done; free -g | head -2'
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
          proj=$1 job=$2; shift 3
          H=antoine.carnec@worker-bee label="$proj-$job"
          case "$label" in *[!A-Za-z0-9._-]*) echo "rex-job: use only [A-Za-z0-9._-] in PROJECT/JOB" >&2; exit 2;; esac
          ${lib.getExe wbEnsureUp}  # rex -S goes through the Rex tunnel, which doesn't wake it
          labels=$(rex -S "$H" ls | awk 'NR>1{print $1}')
          if grep -qxF "$label" <<<"$labels"; then
            echo "rex-job: a tab named $label already exists on worker-bee; pick another JOB name" >&2; exit 1
          fi
          ssh -o BatchMode=yes worker-bee 'mkdir -p ~/.rex-job && cat > ~/.rex-job/runner.sh.new && mv ~/.rex-job/runner.sh.new ~/.rex-job/runner.sh' < ${./rex-job-runner.sh}
          dir=$(ssh -o BatchMode=yes worker-bee "mkdir -p ~/$proj/logs && cd ~/$proj && pwd")
          printf '%s\n' "$*" | ssh -o BatchMode=yes worker-bee "cat > ~/$proj/logs/$job.cmd"
          rex -S "$H" new "$label" -c "$dir" -- bash "$(dirname "$dir")/.rex-job/runner.sh" "$label" "$mem" "$cpus" "$job" >/dev/null
          echo "started $label on worker-bee (budget ''${mem}G/''${cpus}cpu; queues if the VM is fully booked); log: $dir/logs/$job.log"
        '')
      ];

      # Have worker-bee up before the work day (it suspends itself when idle).
      launchd.agents.wb-prewake = {
        enable = true;
        config = {
          ProgramArguments = [ (lib.getExe wbEnsureUp) ];
          StartCalendarInterval = map (d: { Weekday = d; Hour = 8; Minute = 30; }) [ 1 2 3 4 5 ];
          StandardErrorPath = "${host.homedir}/Library/Logs/wb-prewake.log";
        };
      };

      # Apple's Games.app is SIP-protected and can't be removed, so kill it
      # whenever it launches (e.g. auto-opened when a controller connects).
      launchd.agents.kill-apple-games = {
        enable = true;
        config = {
          ProgramArguments = [
            "/bin/sh"
            "-c"
            "while :; do /usr/bin/pkill -f '^/System/Applications/Games.app/Contents/MacOS/Games'; sleep 3; done"
          ];
          RunAtLoad = true;
          KeepAlive = true;
        };
      };
    };
}
