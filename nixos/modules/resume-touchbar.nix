{
  # Observed after deep sleep (Dec 17 wakes): the T2 re-enumerates its USB devices
  # in port order, and the Touch Bar Display (1-6, hid-appletb-kbd) probes ~300 ms
  # before the Touch Bar Backlight (1-7, hid-appletb-bl) registers appletb_backlight.
  # The keyboard driver then logs "Failed to get backlight device", runs without
  # brightness/auto-dim control, and the bar stays dark. At cold boot the backlight
  # driver binds first and this doesn't happen.
  # The same post-resume probe also logs "bce-vhci: [00] URB failed", and the next
  # suspend showed "usb_submit_urb(ctrl) failed" then ~10 s to "usbhid 1-6:1.0:
  # suspend error -5". Hypothesis (unconfirmed): a stuck control URB from that probe
  # stalls usbhid's suspend, and a fresh bind clears it.
  # Fix: once the backlight exists after a resume, unbind and rebind the display's
  # usbhid interface so hid-appletb-kbd probes again and finds the backlight.
  flake.modules.nixos.resume-touchbar = { pkgs, ... }:
    let
      rebind = pkgs.writeShellScript "touchbar-rebind" ''
        set -u
        PATH=${pkgs.coreutils}/bin:${pkgs.systemd}/bin
        # Cold boot binds in the right order; only re-probe after a resume.
        if [ "$(cat /sys/power/suspend_stats/success 2>/dev/null || echo 0)" = 0 ]; then
          echo "no resume yet this boot; nothing to do"
          exit 0
        fi
        # Let the T2 finish enumerating its remaining ports (1-8) first.
        udevadm settle --timeout=10 || echo "udevadm settle timed out; continuing"
        drv=/sys/bus/usb/drivers/usbhid
        name=""
        for intf in "$drv"/*:*; do
          [ -e "$intf" ] || continue
          dev=$(readlink -f "$intf/..")
          [ "$(cat "$dev/idVendor" 2>/dev/null)" = 05ac ] || continue
          [ "$(cat "$dev/idProduct" 2>/dev/null)" = 8302 ] || continue
          name=$(basename "$intf")
        done
        if [ -z "$name" ]; then
          echo "Touch Bar Display (05ac:8302) not bound to usbhid" >&2
          exit 1
        fi
        echo "re-probing Touch Bar Display interface $name"
        if ! echo "$name" > "$drv/unbind"; then
          echo "unbind of $name failed" >&2
          exit 1
        fi
        if ! echo "$name" > "$drv/bind"; then
          echo "bind of $name failed; Touch Bar has no driver" >&2
          exit 1
        fi
        if ! ls -d /sys/bus/hid/drivers/hid-appletb-kbd/0003:05AC:8302.* >/dev/null 2>&1; then
          echo "$name rebound but hid-appletb-kbd did not attach" >&2
          exit 1
        fi
        bl=/sys/class/backlight/appletb_backlight/brightness
        if [ -r "$bl" ]; then
          echo "appletb_backlight brightness now $(cat "$bl")"
        fi
      '';
    in
    {
      services.udev.extraRules = ''
        ACTION=="add", SUBSYSTEM=="backlight", KERNEL=="appletb_backlight", TAG+="systemd", ENV{SYSTEMD_WANTS}+="touchbar-rebind.service"
      '';

      systemd.services.touchbar-rebind = {
        description = "Re-probe the Touch Bar after resume so it finds its backlight";
        serviceConfig = {
          Type = "oneshot";
          ExecStart = rebind;
          TimeoutStartSec = 60;
        };
      };
    };
}
