{ inputs, ... }:
{
  flake.modules.nixos.t2 = { pkgs, lib, ... }: {
    imports = [ inputs.t2.inputs.nixos-hardware.nixosModules.apple-t2 ];
    # Keep the tested kernel but use the firmware extractor that doesn't require KVM.
    hardware.firmware = [
      (pkgs.callPackage "${inputs.firmware-src}/apple/t2/pkgs/brcm-firmware" { version = "sonoma"; })
    ];
  };
}
