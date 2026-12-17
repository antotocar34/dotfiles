{ inputs, ... }:
{
  flake.modules.nixos.gaming = {
    # Only import standalone SteamOS settings; keep GNOME, Mesa and the T2 kernel.
    imports = [
      "${inputs.jovian}/modules/steamos/misc.nix"
      "${inputs.jovian}/modules/steamos/bluetooth.nix"
    ];

    programs.steam.enable = true;
    jovian.steamos = {
      enableZram = true;
      enableProductSerialAccess = false;
      enableBluetoothConfig = true;
    };
  };
}
