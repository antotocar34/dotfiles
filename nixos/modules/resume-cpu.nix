{
  # On S3 resume Linux delays AP MTRR setup until every CPU is up
  # (arch_thaw_secondary_cpus_begin -> cache_aps_delayed_init). Apple's
  # firmware doesn't restore AP MTRRs, so each AP runs uncached and slows the
  # next: CPUs 1-15 took ~21 s to come back versus 4 ms at boot. Offlining the
  # APs before suspend and onlining them after resume uses normal CPU hotplug,
  # which programs each AP's MTRRs as it starts.
  #
  # Offline from a unit ordered before sleep.target, not a system-sleep "pre"
  # hook: systemd-sleep freezes user.slice before running hooks, and offlining
  # there left the T2 speaker stream running for ~250 ms without PipeWire. It
  # underran, and apple-bce then stopped it with a blocking command from its
  # IRQ thread ("BUG: scheduling while atomic" in aaudio_cmd_stop_io).
  flake.modules.nixos.resume-cpu = { pkgs, ... }:
    let
      cpus = pkgs.writeShellScript "resume-cpu" ''
        state=/run/resume-cpu.offlined
        start=$EPOCHREALTIME
        online() {
          # Bring back every CPU this script offlined. Keep failures listed so
          # the next run retries them.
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
          offline)
            online
            # CPU8 shares the boot core's cache settings on this Mac. Keep both
            # threads available for the independent Thunderbolt resume jobs.
            for f in /sys/devices/system/cpu/cpu[0-9]*/online; do
              case "$f" in */cpu0/online|*/cpu8/online) continue ;; esac
              [ "$(< "$f")" = 1 ] || continue
              echo 0 > "$f" && echo "$f" >> "$state"
            done
            ;;
          online) online ;;
          *) exit 0 ;;
        esac
        ms=$(( (''${EPOCHREALTIME/./} - ''${start/./}) / 1000 ))
        echo "resume-cpu: $1: CPUs online $(< /sys/devices/system/cpu/online) after ''${ms} ms"
        exit 0
      '';
      suspendTargets = [ "suspend.target" "suspend-then-hibernate.target" "hybrid-sleep.target" ];
    in
    {
      systemd.services.resume-cpu-offline = {
        description = "Offline non-boot CPUs before suspend for fast resume";
        wantedBy = suspendTargets;
        before = [ "sleep.target" ];
        unitConfig = {
          DefaultDependencies = false;
          StopWhenUnneeded = true;
        };
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
          ExecStart = "${cpus} offline";
          # Safety net if suspend is aborted before the post hook runs; a no-op
          # after a normal resume.
          ExecStop = "${cpus} online";
        };
      };

      # Online right after resume, before systemd-sleep thaws user.slice.
      environment.etc."systemd/system-sleep/resume-cpu".source =
        pkgs.writeShellScript "resume-cpu-hook" ''
          case "$2" in suspend | suspend-then-hibernate | hybrid-sleep) ;; *) exit 0 ;; esac
          [ "$1" = post ] && exec ${cpus} online
          exit 0
        '';
    };
}
