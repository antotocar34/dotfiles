{
  # On S3 resume Linux delays AP MTRR setup until every CPU is up
  # (arch_thaw_secondary_cpus_begin -> cache_aps_delayed_init). Apple's
  # firmware doesn't restore AP MTRRs, so each AP runs uncached and slows the
  # next: CPUs 1-15 took ~21 s to come back versus 4 ms at boot. Offlining the
  # APs before suspend and onlining them after resume uses normal CPU hotplug,
  # which programs each AP's MTRRs as it starts.
  flake.modules.nixos.resume-cpu = { pkgs, ... }: {
    environment.etc."systemd/system-sleep/resume-cpu".source =
      pkgs.writeShellScript "resume-cpu" ''
        state=/run/resume-cpu.offlined
        case "$2" in suspend | suspend-then-hibernate | hybrid-sleep) ;; *) exit 0 ;; esac
        start=$EPOCHREALTIME
        online() {
          # Bring back every CPU this hook offlined, including any left over
          # from an earlier run whose post step failed. Keep failures listed.
          [ -f "$state" ] || return 0
          local f failed=()
          while read -r f; do
            for _ in 1 2 3; do echo 1 > "$f" 2>/dev/null && continue 2; done
            failed+=("$f")
          done < "$state"
          if [ ''${#failed[@]} -eq 0 ]; then
            ${pkgs.coreutils}/bin/rm -f "$state"
          else
            printf '%s\n' "''${failed[@]}" > "$state"
            echo "resume-cpu: failed to online ''${failed[*]}" >&2
          fi
        }
        case "$1" in
          pre)
            online
            for f in /sys/devices/system/cpu/cpu[0-9]*/online; do
              [ "$f" = /sys/devices/system/cpu/cpu0/online ] && continue
              [ "$(< "$f")" = 1 ] || continue
              echo 0 > "$f" && echo "$f" >> "$state"
            done
            ;;
          post) online ;;
        esac
        ms=$(( (''${EPOCHREALTIME/./} - ''${start/./}) / 1000 ))
        echo "resume-cpu: $1 $2: CPUs online $(< /sys/devices/system/cpu/online) after ''${ms} ms"
        exit 0
      '';
  };
}
