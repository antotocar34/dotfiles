{
  # Deep wake spends ~19.6 s between the EC's resume_noirq ("ACPI: EC: interrupt
  # unblocked") and its .resume ("ACPI: EC: event unblocked"). That window is the
  # rest of the noirq phase, the whole early phase, and the .resume callbacks of
  # devices registered before the EC (pm_async=off, so one device at a time).
  # The stock log names none of them, so record per-device callback times
  # (pm_print_times) and per-phase totals (pm_debug_messages), and summarise the
  # last wake with `resume-acpi-report`.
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
    in
    {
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
