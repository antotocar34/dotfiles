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
      age.identityPaths = lib.mkBefore [ "${host.homedir}/.ssh/age_se_no_pass" ];

      home.packages = [
        (pkgs.writeShellScriptBin "code" ''
          exec "/Applications/Visual Studio Code.app/Contents/Resources/app/bin/code" "$@"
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
