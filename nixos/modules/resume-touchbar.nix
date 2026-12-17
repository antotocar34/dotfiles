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
      # BCE recreates its virtual USB hub on wake. Userspace thaws before
      # system-sleep post hooks, while the hub is still scanning port 1.
      fastInput = pkgs.writeShellScript "t2-fast-input" ''
        root=/sys/devices/pci0000:00/0000:00:1b.0/0000:04:00.1/apple-bce/apple-bce/bce-vhci/usb1
        port=$root/1-0:1.0/usb1-port
        [[ -e $root/serial && $(< "$root/serial") == bce-vhci ]] || exit 0
        exec 9< "''${port}1/quirks" || exit 0
        changed=()
        restore() {
          for f in "''${changed[@]}"; do
            if [[ -e $f && $(< "$f") == 00000003 ]]; then echo 0 > "$f"; fi
          done
        }
        # A test activation can be rolled back mid-scan.
        trap restore EXIT
        trap 'exit 0' TERM INT
        for ((n=0; n<250; n++)); do
          if [[ -e ''${port}8/quirks && ! ''${port}1/quirks -ef /proc/self/fd/9 ]]; then
            # OLD_SCHEME | FAST_ENUM: one reset, 10 ms recovery. Leave
            # the T2 Ethernet controller (port 1) and external hubs alone.
            for i in {2..8}; do
              f=$port$i/quirks
              [[ -e $f && $(< "$f") == 00000000 ]] || continue
              changed+=("$f")
              echo 3 > "$f"
            done
            # Restore the default for subsequent resets, including after a
            # stalled probe. No need to wait for networking or the desktop.
            for ((n=0; n<100; n++)); do
              [[ -e $root/1-8/bConfigurationValue ]] && break
              ${pkgs.coreutils}/bin/sleep 0.1
            done
            exit 0
          fi
          ${pkgs.coreutils}/bin/sleep 0.02
        done
      '';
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

      systemd.services.t2-fast-input = {
        description = "Accelerate internal T2 USB enumeration on resume";
        wantedBy = [ "suspend.target" ];
        before = [ "sleep.target" ];
        unitConfig.DefaultDependencies = false;
        serviceConfig = {
          Type = "exec";
          ExecStart = fastInput;
        };
      };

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
        # A second suspend can arrive while modprobe is still binding the HID.
        after = [ "touchbar-kbd-load.service" ];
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
