{
  flake.modules.nixos.gnome = { lib, ... }: {
    services.displayManager.gdm.enable = true;
    services.desktopManager.gnome.enable = true;
    services.xserver.xkb.options = "ctrl:nocaps";
    console.useXkbConfig = true;
    programs.firefox.enable = true;
    programs.dconf.profiles.user.databases = [
      {
        settings."org/gnome/desktop/input-sources".xkb-options = [ "ctrl:nocaps" ];
        settings."org/gnome/shell".favorite-apps = [
          "firefox.desktop"
          "org.gnome.Nautilus.desktop"
          "org.gnome.Console.desktop"
        ];
        # Wayland equivalent of the X1's `xset r rate 350 50`.
        settings."org/gnome/desktop/peripherals/keyboard" = {
          delay = lib.gvariant.mkUint32 350;
          repeat-interval = lib.gvariant.mkUint32 20;
        };
      }
    ];
    services.pipewire = {
      enable = true;
      alsa.enable = true;
      pulse.enable = true;
    };
    hardware.bluetooth.enable = true;
  };
}
