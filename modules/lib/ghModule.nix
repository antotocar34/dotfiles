{
  flake.lib.mkGhModule =
    { name, secretFile }:
    { pkgs, ... }:
    let
      lib = pkgs.lib;
      wrapper = pkgs.writeShellScriptBin name ''
        set -euo pipefail
        ${lib.optionalString pkgs.stdenv.hostPlatform.isDarwin ''
          # Self-heal if macOS purged the agenix temp dir: re-run agenix and wait briefly.
          if [ ! -r "${secretFile}" ]; then
            echo "${name}: secret missing, re-running agenix..." >&2
            /bin/launchctl kickstart "gui/$(id -u)/org.nix-community.home.activate-agenix" || true
            for _ in $(seq 90); do [ -r "${secretFile}" ] && break; sleep 1; done
          fi
        ''}
        export GH_CONFIG_DIR="$(mktemp -d)"
        trap 'rm -rf "$GH_CONFIG_DIR"' EXIT
        cat "${secretFile}" > "$GH_CONFIG_DIR/hosts.yml"
        exec ${pkgs.gh}/bin/gh "$@"
      '';
    in
    {
      home.packages = [ wrapper ];
      programs.bash.initExtra = lib.mkAfter ''
        . ${pkgs.gh}/share/bash-completion/completions/gh.bash
        if type -t __start_gh &>/dev/null; then
          complete -F __start_gh ${name}
        fi
      '';
    };
}
