{
  flake.modules.nixos.workstation = { pkgs, lib, ... }: {
    nixpkgs.config.allowUnfreePredicate = pkg:
      let name = lib.getName pkg;
      in lib.hasPrefix "brcm-firmware" name || builtins.elem name [
        "steam"
        "steam-unwrapped"
      ];
    nix.settings.experimental-features = [ "nix-command" "flakes" ];
    nix.settings.auto-optimise-store = true;
    environment.systemPackages = [ pkgs.git pkgs.just ];
    time.timeZone = "Europe/London";
  };
}
