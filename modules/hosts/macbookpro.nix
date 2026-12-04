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
      age.identityPaths = lib.mkForce [ "${host.homedir}/.ssh/age_se_no_pass" ];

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
            identityFile = lib.mkForce se;
            SecurityKeyProvider = "/usr/lib/ssh-keychain.dylib";
          };
          "github" = {
            identityFile = se;
            identitiesOnly = true;
          };
          "github.int.midasplayer.com" = {
            identityFile = lib.mkForce se;
            identitiesOnly = true;
          };
          "worker-bee".identityFile = lib.mkForce se;
          "x1carbon".identityFile = lib.mkForce se;
          "x1carbon.tn".identityFile = lib.mkForce se;
        };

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
