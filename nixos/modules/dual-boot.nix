{
  flake.modules.nixos.dual-boot = {
    boot.loader.efi = {
      canTouchEfiVariables = false;
      efiSysMountPoint = "/boot/efi";
    };
    boot.loader.grub = {
      enable = true;
      device = "nodev";
      efiSupport = true;
      efiInstallAsRemovable = true;
      extraEntries = ''
        menuentry "T2 live installer (recovery)" {
          search --no-floppy --label --set=root T2INSTALL
          configfile /EFI/BOOT/grub.cfg
        }
      '';
    };
  };
}
