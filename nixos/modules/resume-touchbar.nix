{
  # Observed after deep sleep (Dec 17 wakes): the T2 re-enumerates its USB devices
  # in port order, and the Touch Bar Display (1-6, hid-appletb-kbd) probes ~300 ms
  # before the Touch Bar Backlight (1-7, hid-appletb-bl) registers appletb_backlight.
  # The keyboard driver then logs "Failed to get backlight device", runs without
  # brightness/auto-dim control, and the bar stays dark. The next suspend also showed
  # "usb_submit_urb(ctrl) failed" then ~10 s to "usbhid 1-6:1.0: suspend error -5"
  # (cause unconfirmed). A USB unbind/bind of 1-6:1.0 after resume failed with -110
  # and left the bar driverless, so don't touch the USB layer.
  # Prevention: never let hid-appletb-kbd auto-load by alias (blacklist). Load it by
  # name only once appletb_backlight exists (boot and every resume), and unload it
  # before each sleep. While it is unloaded hid-generic holds the display, and
  # loading the module re-probes it at the HID level (hid-core reprobe of
  # hid-generic devices), with the backlight already registered.
  flake.modules.nixos.resume-touchbar = { pkgs, ... }:
    let
      kmod = "${pkgs.kmod}/bin";
      load = pkgs.writeShellScript "touchbar-kbd-load" ''
        set -u
        if ! ${kmod}/modprobe hid_appletb_kbd; then
          echo "modprobe hid_appletb_kbd failed" >&2
          exit 1
        fi
        for _ in 1 2 3 4 5 6 7 8 9 10; do
          for d in /sys/bus/hid/drivers/hid-appletb-kbd/0003:05AC:8302.*; do
            if [ -e "$d" ]; then
              echo "hid-appletb-kbd bound to ''${d##*/}"
              exit 0
            fi
          done
          ${pkgs.coreutils}/bin/sleep 0.5
        done
        echo "hid_appletb_kbd loaded but no Touch Bar Display bound to it" >&2
        exit 1
      '';
      unload = pkgs.writeShellScript "touchbar-kbd-unload" ''
        set -u
        [ -d /sys/module/hid_appletb_kbd ] || exit 0
        # rmmod, not modprobe -r: the latter also drops the softdep hid_appletb_bl.
        if ! ${kmod}/rmmod hid_appletb_kbd; then
          echo "rmmod hid_appletb_kbd failed; suspending with it loaded" >&2
          exit 1
        fi
        echo "hid_appletb_kbd unloaded before sleep"
      '';
    in
    {
      boot.blacklistedKernelModules = [ "hid_appletb_kbd" ];

      services.udev.extraRules = ''
        ACTION=="add", SUBSYSTEM=="backlight", KERNEL=="appletb_backlight", TAG+="systemd", ENV{SYSTEMD_WANTS}+="touchbar-kbd-load.service"
      '';

      systemd.services.touchbar-kbd-load = {
        description = "Load the Touch Bar keyboard driver once its backlight exists";
        serviceConfig = {
          Type = "oneshot";
          ExecStart = load;
          TimeoutStartSec = 30;
        };
      };

      systemd.services.touchbar-kbd-unload = {
        description = "Unload the Touch Bar keyboard driver before sleep";
        wantedBy = [ "sleep.target" ];
        before = [ "sleep.target" ];
        unitConfig.DefaultDependencies = false;
        serviceConfig = {
          Type = "oneshot";
          ExecStart = unload;
          TimeoutStartSec = 20;
        };
      };
    };
}
