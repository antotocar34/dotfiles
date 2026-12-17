{
  # Deep wake spent ~19.9 s between the EC's resume_noirq ("ACPI: EC: interrupt
  # unblocked") and its .resume ("EC: event unblocked"): the PCI noirq resume
  # phase. pm_print_times (2026-12-17) put it in the two Titan Ridge Thunderbolt
  # chains: upstream ports 06:00.0 / 7c:00.0 (PEG1/PEG2.UPSB, ~6.4 s each, most
  # likely Apple's _PS0) then NHIs 08:00.0 / 7e:00.0 (~3 s each), plus the Wi-Fi
  # root port 00:1c.0 (RP01, 1 s). pm_async=off (needed for the T2's apple-bce
  # stack) ran these one after another.
  #
  # Fix: around each sleep, let only those independent subtrees run async and
  # keep every other device sync, so the T2/NVMe/GPU ordering is unchanged but
  # the two chains can overlap each other and the rest. Devices
  # in the subtrees still wait for their parents, so each chain keeps its order.
  # Revert: drop this module;
  # nothing persists across boots.
  #
  # pm_print_times/pm_debug_messages stay on to measure it; `resume-acpi-report`
  # summarises the last wake.
  flake.modules.nixos.resume-acpi = { pkgs, ... }:
    let
      report = pkgs.writers.writePython3Bin "resume-acpi-report" { flakeIgnore = [ "E501" ]; } ''
        import json
        import re
        import subprocess
        import sys

        TOP = int(sys.argv[1]) if len(sys.argv) > 1 else 25
        raw = subprocess.run(
            ["${pkgs.systemd}/bin/journalctl", "-b", "-k", "-o", "json",
             "--output-fields=MESSAGE,_SOURCE_MONOTONIC_TIMESTAMP"],
            capture_output=True, text=True, check=True).stdout
        rows = []
        for line in raw.splitlines():
            r = json.loads(line)
            m = r.get("MESSAGE")
            if isinstance(m, list):
                m = bytes(m).decode("utf8", "replace")
            t = r.get("_SOURCE_MONOTONIC_TIMESTAMP")
            if t and m:
                rows.append((int(t) / 1e6, m))
        entries = [i for i, (_, m) in enumerate(rows)
                   if m.startswith("PM: suspend entry")]
        if not entries:
            print("no suspend this boot")
            sys.exit(0)
        wake = rows[entries[-1]:]
        # Stop at "suspend exit": APs onlined later by userspace aren't resume.
        exits = [i for i, (_, m) in enumerate(wake)
                 if m.startswith("PM: suspend exit")]
        if exits:
            wake = wake[:exits[0] + 1]


        def first(pat):
            return next((t for t, m in wake if re.search(pat, m)), None)


        marks = [("suspend entry", r"^PM: suspend entry"),
                 ("non-boot CPUs disabled", r"Disabling non-boot CPUs"),
                 ("low-level resume", r"Low-level resume complete"),
                 ("last CPU up", r"^CPU\d+ is up"),
                 ("ACPI waking", r"Waking up from system sleep"),
                 ("EC interrupt unblocked", r"EC: interrupt unblocked"),
                 ("EC event unblocked", r"EC: event unblocked"),
                 ("suspend exit", r"^PM: suspend exit")]
        cpu_up = [t for t, m in wake if re.match(r"CPU\d+ is up", m)]
        print("Last wake (kernel source timestamps, s):")
        prev = None
        for name, pat in marks:
            t = cpu_up[-1] if name == "last CPU up" and cpu_up else first(pat)
            if t is None:
                continue
            d = f"  (+{t - prev:7.3f})" if prev is not None else ""
            print(f"  {t:12.6f} {name}{d}")
            prev = t
        gap0, gap1 = first(r"EC: interrupt unblocked"), first(r"EC: event unblocked")
        if gap0 and gap1:
            print(f"EC gap: {gap1 - gap0:.3f} s")
        print("\nPhase totals (pm_debug_messages):")
        for t, m in wake:
            if re.search(r"of devices complete after", m):
                print(f"  {t:12.6f} {m}")
        cb = re.compile(r"^(?P<dev>.+?): (?P<cb>\S+) returned (?P<rc>-?\d+)"
                        r" after (?P<us>\d+) usecs")
        calls = []
        for t, m in wake:
            g = cb.match(m)
            if g:
                calls.append((int(g["us"]), t, g["dev"], g["cb"], g["rc"]))
        if not calls:
            print("\nNo per-device times; is /sys/power/pm_print_times 1?")
            sys.exit(0)
        in_gap = [c for c in calls if gap0 and gap1 and gap0 <= c[1] <= gap1]
        print(f"\n{len(calls)} timed callbacks, {len(in_gap)} inside the EC gap"
              f" summing {sum(c[0] for c in in_gap) / 1e6:.3f} s")
        print(f"Slowest {TOP} callbacks this wake:")
        for us, t, dev, name, rc in sorted(calls, reverse=True)[:TOP]:
            tag = "GAP" if (gap0 and gap1 and gap0 <= t <= gap1) else "   "
            err = "" if rc == "0" else " rc=" + rc
            print(f"  {us / 1e3:10.1f} ms {tag} ends {t:12.6f} {name} {dev}{err}")
      '';

      # sysfs paths of the subtrees allowed to suspend/resume asynchronously.
      asyncRoots = [
        "/sys/devices/pci0000:00/0000:00:01.1" # Thunderbolt PEG1
        "/sys/devices/pci0000:00/0000:00:01.2" # Thunderbolt PEG2
        "/sys/devices/pci0000:00/0000:00:1c.0" # RP01: brcmfmac Wi-Fi
      ];

      prepare = pkgs.writeShellScript "prepare-resume-acpi" ''
        set -eo pipefail
        PATH=${pkgs.coreutils}/bin:${pkgs.findutils}/bin
        find /sys/devices -path '*/power/async' -type f -print0 | while IFS= read -r -d "" f; do
          for r in ${toString asyncRoots}; do
            case "$f" in "$r"/power/async|"$r"/*/power/async) continue 2 ;; esac
          done
          [ -e "$f" ] || continue
          read -r cur < "$f"
          [ "$cur" = disabled ] || echo disabled > "$f"
        done
        cat /sys/power/pm_async > /run/resume-acpi.pm_async
        echo 1 > /sys/power/pm_async
      '';
      restore = pkgs.writeShellScript "restore-resume-acpi" ''
        [ -f /run/resume-acpi.pm_async ] || exit 0
        ${pkgs.coreutils}/bin/cat /run/resume-acpi.pm_async > /sys/power/pm_async &&
          ${pkgs.coreutils}/bin/rm -f /run/resume-acpi.pm_async
      '';
    in
    {
      # Like CPU offlining, the sysfs sweep must finish before PipeWire freezes.
      systemd.services.resume-acpi-prepare = {
        wantedBy = [ "suspend.target" ];
        before = [ "sleep.target" "resume-cpu-offline.service" ];
        unitConfig = {
          DefaultDependencies = false;
          StopWhenUnneeded = true;
        };
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
          ExecStart = prepare;
          ExecStopPost = restore;
        };
      };

      # Devices that appear later (the T2 re-creates its USB devices at every
      # wake) default to async; keep them sync like the pre-sleep sweep does.
      services.udev.extraRules = ''
        ACTION=="add", TEST=="power/async", DEVPATH!="/devices/pci0000:00/0000:00:01.1|/devices/pci0000:00/0000:00:01.1/*|/devices/pci0000:00/0000:00:01.2|/devices/pci0000:00/0000:00:01.2/*|/devices/pci0000:00/0000:00:1c.0|/devices/pci0000:00/0000:00:1c.0/*", ATTR{power/async}="disabled"
      '';

      # 256 KiB isn't enough for one timed suspend/resume (journald is frozen
      # across it). Takes effect at the next boot.
      boot.kernelParams = [ "log_buf_len=4M" ];

      # Applied by systemd-tmpfiles at boot and on every switch, no reboot needed.
      systemd.tmpfiles.rules = [
        "w /sys/power/pm_print_times - - - - 1"
        "w /sys/power/pm_debug_messages - - - - 1"
      ];

      environment.systemPackages = [ report ];
      systemd.services.wake-report.serviceConfig.ExecStartPost = "${report}/bin/resume-acpi-report 10";
    };
}
