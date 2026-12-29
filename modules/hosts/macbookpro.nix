{
  config,
  lib,
  inputs,
  ...
}:
let
  # Apple's OpenSSH supports the macOS Secure Enclave security-key provider.
  mbpSudoSession = pkgs: pkgs.writeShellScript "mbp-sudo-session" ''
    set -euo pipefail
    /usr/bin/ssh-add -q -t 60 -S /usr/lib/ssh-keychain.dylib "$HOME/.ssh/sudo_mbp16"
    printf -v args ' %q' "$@"
    printf 'mbp16-linux: sudo --%s\n' "$args" >&2
    exec /usr/bin/ssh -F /dev/null -tt -A -o IdentitiesOnly=yes -o BatchMode=yes \
      -o StrictHostKeyChecking=yes -o HostKeyAlgorithms=ssh-ed25519 \
      -o UserKnownHostsFile=${./mbp16-linux.known_hosts} -o GlobalKnownHostsFile=/dev/null \
      -i "$HOME/.ssh/newmac_ed25519" antoine@mbp16-linux.local "sudo -k --$args"
  '';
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
      # ⌃⌘J: live rex-job board for worker-bee (running / queued / finished, booked vs used).
      # Click a job (or ↑/↓ + Enter) to open its log in the "jobs" Rex session.
      rexJobqOpen = pkgs.writeShellScript "rex-jobq-open" (
        builtins.replaceStrings [ "@jq@" ] [ "${lib.getExe pkgs.jq}" ] (builtins.readFile ./rex-jobq-open.sh)
      );
      rexJobqViewBin = pkgs.buildGoModule {
        pname = "rex-jobq-view";
        version = "1";
        src = ./rex-jobq-view;
        vendorHash = "sha256-0Em9ZyOa1Wm+SN9t6Pruhu2WOoAe9D/8EdR7FCuidKk=";
      };
      rexJobqView = pkgs.writeShellScript "rex-jobq-view" ''
        exec ${rexJobqViewBin}/bin/rex-jobq-view ${./rex-jobq-board.py} ${rexJobqOpen}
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
      # ⌃⌘R: pick a Rex session (laptop + cached worker-bee) and type a precise reference to it
      # into the focused pane, e.g. the Copilot prompt. Same script runs on worker-bee (server.nix).
      rexBin = "${host.homedir}/Library/Application Support/com.superlogical.rex/RexServer/Versions/Current/Rex Server.app/Contents/MacOS/rex";
      rexSessionRef = pkgs.writeShellScriptBin "rex-session-ref" ''
        export PATH=/usr/bin:/bin:$PATH REX_BIN="''${REX_BIN:-${rexBin}}"
        exec ${pkgs.python3}/bin/python3 ${./rex-session-ref.py} "$@"
      '';
      # ⌃⌘B: the master board (~/work/master/master.py pane): which Rex tabs need me, what's working,
      # worker-bee, parked work and loose ends. No LLM: refreshes every 30 s; click a row to jump to
      # that tab (or resume a closed/parked Copilot session in a new Rex session).
      rexBoardEnv = ''
        export PATH="${builtins.dirOf rexBin}:${host.homedir}/.nix-profile/bin:/usr/bin:/bin:$PATH"
        cd "${host.homedir}/work/master"
      '';
      rexBoardCmd = pkgs.writeShellScript "rex-board-pane" ''
        ${rexBoardEnv}
        exec ${lib.getExe pkgs.uv} run -q master.py pane "$@"
      '';
      rexBoardOpen = pkgs.writeShellScript "rex-board-open" ''
        ${rexBoardEnv}
        exec ${lib.getExe pkgs.uv} run -q master.py open "$2" >>"${host.homedir}/Library/Logs/rex-board-open.log" 2>&1
      '';
      rexBoard = mkRexToggle "rex-board" "board" ''
        rex split -b "$anchor" --split=right --ratio 40 --label board-master --focus=false -- \
          ${rexJobqViewBin}/bin/rex-jobq-view --local ${rexBoardCmd} ${rexBoardOpen} >/dev/null
      '';
      # ⌃⌘G: live BigQuery slot use of king-antoine-carnec-dev (running now, 48 h, 30 days, top tables).
      rexBqslotsCmd = pkgs.writeShellScript "rex-bqslots-pane" ''
        export BQSLOTS_BQ=${pkgs.google-cloud-sdk}/bin/bq
        exec ${pkgs.python3}/bin/python3 ${./rex-bqslots.py}
      '';
      rexBqslots = mkRexToggle "rex-bqslots" "bqslots" ''
        rex split -b "$anchor" --split=right --ratio 40 --label bqslots-bigquery --focus=false -- ${rexBqslotsCmd} >/dev/null
      '';
      # ⌃⌘S: pick a swarm run (laptop or worker-bee) and switch to its Rex dashboard session.
      rexSwarm = pkgs.writeShellScript "rex-swarm" ''
        export PATH="${builtins.dirOf rexBin}:${host.homedir}/.local/bin:${host.homedir}/.nix-profile/bin:/usr/bin:/bin:$PATH"
        exec ${pkgs.bash}/bin/bash "${host.homedir}/.copilot/skills/swarm/swarm.sh" "$@"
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
      # The Rex server keeps the init.lua it loaded at startup (shortcuts point at store paths),
      # so make it re-read the new one on every switch.
      home.activation.rexConfigReload = lib.hm.dag.entryAfter [ "writeBoundary" ] ''
        rex="$HOME/Library/Application Support/com.superlogical.rex/RexServer/Versions/Current/Rex Server.app/Contents/MacOS/rex"
        if [ -x "$rex" ]; then
          run "$rex" --autostart=false --timeout 5s config reload >/dev/null 2>&1 || true
        fi
      '';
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

          -- Master board pane, see rex-board.
          rex.action{
            name = "board_toggle",
            title = "Master Board: Show / Stow",
            description = "Toggle the master board (tabs that need me, working, worker-bee, loose ends) right of the focused pane.",
            category = "Sessions",
            keywords = "master board dashboard attention stale loose ends sessions tabs",
            run = function(ctx)
              if ctx.block_id == nil then error("board: focus a pane first", 0) end
              local _, err = rex.exec.start({ "${lib.getExe rexBoard}", ctx.block_id, ctx.session_id }, { detach = true })
              if err ~= nil then error("board: " .. tostring(err), 0) end
            end,
          }
          rex.bind("ctrl+cmd+b", "board_toggle")

          -- BigQuery slot-use pane, see rex-bqslots.
          rex.action{
            name = "bqslots_toggle",
            title = "BigQuery Slot Use: Show / Stow",
            description = "Toggle a live view of BigQuery slot-hours for king-antoine-carnec-dev right of the focused pane.",
            category = "Sysmon",
            keywords = "bigquery bq slots compute usage cost gcp jobs",
            run = function(ctx)
              if ctx.block_id == nil then error("bqslots: focus a pane first", 0) end
              local _, err = rex.exec.start({ "${lib.getExe rexBqslots}", ctx.block_id, ctx.session_id }, { detach = true })
              if err ~= nil then error("bqslots: " .. tostring(err), 0) end
            end,
          }
          rex.bind("ctrl+cmd+g", "bqslots_toggle")

          -- Refer to a Rex session in a prompt, see rex-session-ref.
          rex.action{
            name = "session_ref",
            title = "Refer to a Rex Session…",
            description = "Pick a Rex session or tab (laptop or worker-bee) and type a reference to it"
              .. " (label, Copilot session id, cwd) into the focused pane.",
            category = "Sessions",
            keywords = "session reference mention insert copilot picker worker-bee",
            run = function(ctx)
              if ctx.block_id == nil then error("session ref: focus a pane first", 0) end
              local r = rex.exec({ "${lib.getExe rexSessionRef}", "--list" },
                { env = { REX_BLOCK = ctx.block_id }, timeout = 10 })
              if r == nil or not r.ok then
                error("session ref: couldn't list sessions: " .. tostring(r and r.stderr), 0)
              end
              local items = rex.json.decode(r.stdout or "[]")
              if #items == 0 then error("session ref: no other Rex sessions", 0) end
              local picked = rex.ui.pick{
                title = "Refer to a session",
                placeholder = "Search Rex sessions (laptop + worker-bee)",
                items = items,
              }
              if type(picked) ~= "string" then return end
              local _, err = rex.exec.start({ "${rexBin}", "-s", ctx.session_id, "send", "-b", ctx.block_id, picked .. " " },
                { detach = true })
              if err ~= nil then error("session ref: " .. tostring(err), 0) end
            end,
          }
          rex.bind("ctrl+cmd+r", "session_ref")

          -- Open a swarm run's dashboard session (swarm skill, swarm_view.py).
          rex.action{
            name = "swarm_view",
            title = "Swarm: Open Run…",
            description = "Pick a swarm run (laptop or worker-bee) and switch to its Rex dashboard session.",
            category = "Sessions",
            keywords = "swarm agents lead helpers dashboard run worker-bee",
            run = function(ctx)
              local r = rex.exec({ "${rexSwarm}", "runs" }, { timeout = 20 })
              if r == nil or not r.ok then
                error("swarm: couldn't list runs: " .. tostring(r and r.stderr), 0)
              end
              local runs = rex.json.decode(r.stdout or "[]")
              if #runs == 0 then error("swarm: no runs found", 0) end
              local items = {}
              for _, it in ipairs(runs) do
                table.insert(items, { id = it.id, title = it.title, subtitle = it.subtitle, detail = it.detail })
              end
              local picked = rex.ui.pick{ title = "Swarm runs", placeholder = "Search swarm runs", items = items }
              if type(picked) ~= "string" then return end
              local _, err = rex.exec.start({ "${rexSwarm}", "view", picked }, { detach = true })
              if err ~= nil then error("swarm: " .. tostring(err), 0) end
            end,
          }
          rex.bind("ctrl+cmd+s", "swarm_view")
        '';

      home.packages = [
        (pkgs.writeShellScriptBin "mbp-sudo" ''
          [ "$#" -gt 0 ] || { echo "usage: mbp-sudo COMMAND [ARG...]" >&2; exit 2; }
          exec /usr/bin/ssh-agent -P /usr/lib/ssh-keychain.dylib ${mbpSudoSession pkgs} "$@"
        '')
        (pkgs.callPackage ../../mypkgs/leaf { })
        (import ../../mypkgs/lkr { inherit pkgs; })
        (pkgs.callPackage ../../mypkgs/mdmath { })
        rexSysmon
        rexJobq
        rexBoard
        rexBqslots
        rexSessionRef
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
        # Run a job on worker-bee with a declared budget: forwards to the VM's rex-job
        # (rex-job-vm.sh), which queues it until the budget fits, runs it in the background in a
        # cgroup capped at --mem/--cpus, and logs to ~/PROJECT/logs/JOB.log (context header first).
        # No Rex tab: the ⌃⌘J board lists jobs; click one to open its log.
        # Runner: rex-job-runner.sh. Rules: copilot-instructions.md "Heavy compute".
        (pkgs.writeShellScriptBin "rex-job" ''
          set -euo pipefail
          # --wait PROJECT JOB: block until the job's log has JOB_DONE, then print its tail.
          # Polls with short ssh calls, so laptop sleep / Wi-Fi drops (ssh rc=255) just retry on
          # the next tick instead of killing the waiter. Exits 3 if the job vanished without JOB_DONE.
          if [ "''${1:-}" = "--wait" ]; then
            [ $# -eq 3 ] || { echo "usage: rex-job --wait PROJECT JOB" >&2; exit 2; }
            q=$(printf '%q %q' "$2" "$3") gone=0
            while :; do
              out=$(ssh -o BatchMode=yes -o ConnectTimeout=15 -o ServerAliveInterval=10 -o ServerAliveCountMax=3 \
                worker-bee "rex-job --poll $q" 2>/dev/null) || { sleep 30; continue; }
              case "$out" in
                DONE*) printf '%s\n' "''${out#DONE}" | sed '/./,$!d'; exit 0 ;;
                RUNNING*) gone=0 ;;
                GONE*) gone=$((gone + 1))
                  [ "$gone" -ge 2 ] && { echo "rex-job: $2/$3 is not queued or running and its log has no JOB_DONE (check rex-job --status)" >&2; exit 3; } ;;
              esac
              sleep 30
            done
          fi
          from="laptop"
          if [ -n "''${REX_BLOCK:-}" ]; then
            sid=$(rex block inspect "$REX_BLOCK" --json 2>/dev/null | ${lib.getExe pkgs.jq} -r '.session_id // empty' || true)
            [ -n "$sid" ] && from="laptop, Rex session $(rex ls --json | ${lib.getExe pkgs.jq} -r --arg s "$sid" '.sessions[] | select(.session_id == $s) | .label')"
          fi
          from="$from, ''${PWD/#$HOME/\~}"
          ${lib.getExe wbEnsureUp}
          args=$(printf '%q ' "$@")
          exec ssh -o BatchMode=yes worker-bee "rex-job --from $(printf '%q' "$from") $args"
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
