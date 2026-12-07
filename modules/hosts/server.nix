{
  config,
  inputs,
  lib,
  ...
}:
let
  mkHomeConfiguration = import ./_mkHomeConfiguration.nix { inherit config inputs; };
  hostname = "server";
  configuration = mkHomeConfiguration {
    user = lib.fileContents ./.server.user;
    hostname = lib.fileContents ./.server.hostname;
    system = "x86_64-linux";
    symbol = ">";
    homeManagerModules = [
      "base"
      "cli"
      "agents"
      "work-server"
      hostname
    ];
    isDesktop = false;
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
      # age.identityPaths = lib.mkBefore ["${host.homedir}/.ssh/age.mac.noauth"];

      # rex-job for agents running on the VM (same runner and queue as the laptop's rex-job).
      home.packages = [
        (pkgs.writeShellScriptBin "rex-job" (
          builtins.replaceStrings [ "@runner@" ] [ "${./rex-job-runner.sh}" ] (builtins.readFile ./rex-job-vm.sh)
        ))
        # Lists this VM's Rex sessions for the laptop's ⌃⌘R session picker (macbookpro.nix).
        (pkgs.writeShellScriptBin "rex-session-ref" ''
          exec ${pkgs.python3}/bin/python3 ${./rex-session-ref.py} "$@"
        '')
      ];

      # Auto-sleep: suspend this VM when idle (rules in wb-idle-check.sh); the laptop's
      # ssh config resumes it on demand. `touch ~/.wb-sleep/dry-run` = log only,
      # `touch ~/.wb-sleep/disabled` = off.
      systemd.user.services.wb-idle-check = {
        Unit.Description = "Suspend worker-bee when idle";
        Service = {
          Type = "oneshot";
          ExecStart = "${pkgs.bash}/bin/bash ${./wb-idle-check.sh}";
        };
      };
      systemd.user.timers.wb-idle-check = {
        Unit.Description = "Check every 5 min whether worker-bee is idle";
        Timer = {
          OnBootSec = "5min";
          OnUnitActiveSec = "5min";
        };
        Install.WantedBy = [ "timers.target" ];
      };
    };
}
