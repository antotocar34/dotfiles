{ config, inputs, ... }:
{
  flake.nixosConfigurations.mbp16-linux = inputs.t2.inputs.nixpkgs.lib.nixosSystem {
    system = "x86_64-linux";
    modules = [ config.flake.modules.nixos.mbp16-linux ];
  };

  flake.modules.nixos.mbp16-linux = {
    imports = with config.flake.modules.nixos; [
      ../hardware-configuration.nix
      t2
      resume-touchbar
      resume-cpu
      resume-acpi
      dual-boot
      workstation
      gnome
      gaming
      network
      access
    ];
    networking.hostName = "mbp16-linux";
    system.stateVersion = "26.05";
  };
}
