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
        '';

      home.packages = [
        (pkgs.callPackage ../../mypkgs/leaf { })
        (pkgs.writeShellScriptBin "code" ''
          exec "/Applications/Visual Studio Code.app/Contents/Resources/app/bin/code" "$@"
        '')
        # Close Rex sessions by id or label. The Copilot shell tool refuses any command
        # containing "kill" without a numeric PID, so agents (the master session) use this.
        (pkgs.writeShellScriptBin "rex-close" ''
          [ $# -gt 0 ] || { echo "usage: rex-close SESSION..." >&2; exit 2; }
          exec rex session kill "$@"
        '')
        # Run a job on worker-bee in its own Rex tab: per-job log, true exit code (pipefail),
        # tab closes itself on success and drops to a shell on failure. See copilot-instructions.md.
        (pkgs.writeShellScriptBin "rex-job" ''
          set -euo pipefail
          usage() { echo "usage: rex-job PROJECT JOB -- COMMAND...   (runs in ~/PROJECT on worker-bee, log ~/PROJECT/logs/JOB.log)" >&2; exit 2; }
          [ $# -ge 4 ] && [ "$3" = "--" ] || usage
          proj=$1 job=$2; shift 3
          H=antoine.carnec@worker-bee label="$proj-$job"
          case "$label" in *[!A-Za-z0-9._-]*) echo "rex-job: use only [A-Za-z0-9._-] in PROJECT/JOB" >&2; exit 2;; esac
          labels=$(rex -S "$H" ls | awk 'NR>1{print $1}')
          if grep -qxF "$label" <<<"$labels"; then
            echo "rex-job: a tab named $label already exists on worker-bee; pick another JOB name" >&2; exit 1
          fi
          dir=$(ssh -o BatchMode=yes worker-bee "mkdir -p ~/$proj/logs && cd ~/$proj && pwd")
          { echo 'set -o pipefail'
            echo "( $* ) 2>&1 | tee logs/$job.log"
            echo 'rc=$?'
            echo "echo \"JOB_DONE rc=\$rc\" >> logs/$job.log"
            echo "if [ \$rc -eq 0 ]; then rex session kill $label; fi"
            echo "echo; echo \"job failed (rc=\$rc); tab kept for inspection. Close it with: rex-close -S $H $label\""
            echo 'exec bash'
          } | ssh -o BatchMode=yes worker-bee "cat > ~/$proj/logs/$job.sh"
          rex -S "$H" new "$label" -c "$dir" -- bash "logs/$job.sh" >/dev/null
          echo "started $label on worker-bee; log: $dir/logs/$job.log"
        '')
      ];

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
