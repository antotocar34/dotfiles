{ inputs, ... }:
{
  flake.modules.nixos.t2 = { pkgs, lib, ... }: {
    imports = [ inputs.t2.inputs.nixos-hardware.nixosModules.apple-t2 ];
    # Keep the tested kernel but use the firmware extractor that doesn't require KVM.
    hardware.firmware = [
      (pkgs.callPackage "${inputs.firmware-src}/apple/t2/pkgs/brcm-firmware" { version = "sonoma"; })
    ];

    powerManagement.resumeCommands = ''
      ${pkgs.systemd}/bin/systemctl --no-block restart wake-report.service
    '';
    systemd.services.wake-report = {
      description = "Record T2 resume and Wi-Fi timings";
      serviceConfig.Type = "oneshot";
      script = ''
        # Give Wi-Fi time to reconnect without delaying the desktop.
        ${pkgs.coreutils}/bin/sleep 30
        ${pkgs.systemd}/bin/journalctl -b --no-pager -o short-iso-precise -n 80 \
          --grep='(?i)PM: (suspend|resume|devices|dpm)|waking up|timed? ?out|apple[-_]bce|t2bce|brcmfmac|amdgpu|i915|networkmanager state|device \(wl[^)]*\): state change' \
          _TRANSPORT=kernel + _SYSTEMD_UNIT=NetworkManager.service + _SYSTEMD_UNIT=systemd-suspend.service
      '';
    };
  };
}
