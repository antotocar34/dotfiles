{
  # Deep wake spent ~19.9 s between the EC's resume_noirq ("ACPI: EC: interrupt
  # unblocked") and its .resume ("EC: event unblocked"): the PCI noirq resume
  # phase. pm_print_times (2026-12-17) put it in the two Titan Ridge Thunderbolt
  # chains: upstream ports 06:00.0 / 7c:00.0 (PEG1/PEG2.UPSB, ~6.4 s each) then
  # NHIs 08:00.0 / 7e:00.0 (~3 s each), plus the Wi-Fi root port 00:1c.0 (1 s).
  #
  # Parallel resume on both boot-core threads cut this to 15.1 s. Keeping only
  # the two internal NHIs out of D3cold then cut it to 5.0 s by avoiding the
  # upstream bridge stalls (https://github.com/open-acpica/acpica/pull/1236).
  # With the rule in place from boot, only RP01 remained (~1 s each way).
  # Keeping its BCM4364 endpoint out of D3cold during sleep cut both RP01
  # callbacks below 1 ms. Sleep power impact is unknown.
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
        resume = next((t for t, m in wake if "Low-level resume complete" in m), None)
        if resume is not None:
            print("Seconds from low-level resume (registration, not first use):")
            for label, marker in [
                ("kernel exit", "PM: suspend exit"),
                ("keyboard/trackpad", "input: Apple Inc. Apple Internal Keyboard / Trackpad as"),
                ("Touch Bar", "input: Apple Inc. Touch Bar Display as"),
                ("T2 USB timeout", "usb 1-1: can't set config #1, error -110"),
            ]:
                times = [f"{t - resume:.3f}" for t, m in wake
                         if resume <= t <= resume + 30 and m.startswith(marker)]
                if times or label != "T2 USB timeout":
                    print(f"  {label}: {', '.join(times) or 'not observed'}")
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

      asyncRoots = [
        "/sys/devices/pci0000:00/0000:00:01.1" # Thunderbolt PEG1
        "/sys/devices/pci0000:00/0000:00:01.2" # Thunderbolt PEG2
        "/sys/devices/pci0000:00/0000:00:1c.0" # RP01: brcmfmac Wi-Fi
      ];

      wifi = "/sys/devices/pci0000:00/0000:00:1c.0/0000:05:00.0";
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
        # Change only the internal BCM4364, not the bridge or its driver.
        if [[ $(< ${wifi}/vendor) == 0x14e4 && $(< ${wifi}/device) == 0x4464 &&
              $(< ${wifi}/d3cold_allowed) == 1 ]]; then
          echo 1 > /run/resume-acpi.wifi-d3cold
          echo 0 > ${wifi}/d3cold_allowed
        fi
      '';
      restore = pkgs.writeShellScript "restore-resume-acpi" ''
        if [ -f /run/resume-acpi.wifi-d3cold ]; then
          echo 1 > ${wifi}/d3cold_allowed &&
            ${pkgs.coreutils}/bin/rm -f /run/resume-acpi.wifi-d3cold
        fi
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

      services.udev.extraRules = ''
        ACTION=="add", SUBSYSTEM=="pci", KERNEL=="0000:08:00.0|0000:7e:00.0", ATTR{vendor}=="0x8086", ATTR{device}=="0x15eb", ATTR{d3cold_allowed}="0"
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
