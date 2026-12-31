{
  flake.modules.homeManager.desktop =
    {
      config,
      pkgs,
      lib,
      ...
    }:
    let
      isDarwin = pkgs.stdenv.hostPlatform.isDarwin;
      stableSkhdDir = "${config.home.homeDirectory}/.local/bin";
      stableSkhdBin = "${stableSkhdDir}/skhd";
      stableSkhdVersionFile = "${stableSkhdDir}/.skhd-version";
    in
    {
      services.skhd = lib.mkIf isDarwin {
        enable = true;
        config =
          let
            focus =
              name:
              "/usr/bin/env osascript -e 'tell application \"${name}\" to reopen' -e 'tell application \"${name}\" to activate'";
            applicationShortcut = name: shortcut: "${shortcut} : ${focus name} || /usr/bin/env open -a ${name}";
          in
          ''
            ${applicationShortcut "Rex" "shift + cmd - return"}
            ${applicationShortcut "Slack" "shift + cmd - s"}
            ${applicationShortcut "Visual Studio Code" "shift + cmd - c"}
            ${applicationShortcut "Spotify" "shift + cmd - m"}
            ${applicationShortcut "Obsidian" "shift + cmd - o"}
            ${applicationShortcut "Google Chrome" "shift + cmd - b"}
          '';

      };

      # Copy skhd to a stable path and only replace it on actual version bumps,
      # so nixpkgs SDK/stdenv rebuilds keep the same path and CDHash for macOS TCC.
      home.activation.installStableSkhd = lib.mkIf isDarwin (
        lib.hm.dag.entryBetween [ "setupLaunchAgents" ] [ "writeBoundary" ] ''
          skhd_dir=${lib.escapeShellArg stableSkhdDir}
          skhd_bin=${lib.escapeShellArg stableSkhdBin}
          skhd_ver_file=${lib.escapeShellArg stableSkhdVersionFile}
          want_ver=${lib.escapeShellArg pkgs.skhd.version}
          have_ver=""
          if [ -f "$skhd_ver_file" ]; then
            have_ver="$(${pkgs.coreutils}/bin/cat "$skhd_ver_file")"
          fi
          if [ ! -f "$skhd_bin" ] || [ -L "$skhd_bin" ] || [ "$have_ver" != "$want_ver" ]; then
            run ${pkgs.coreutils}/bin/mkdir -p "$skhd_dir"
            run ${pkgs.coreutils}/bin/rm -f "$skhd_bin"
            run ${pkgs.coreutils}/bin/cp ${lib.escapeShellArg "${pkgs.skhd}/bin/skhd"} "$skhd_bin"
            run ${pkgs.coreutils}/bin/chmod 0755 "$skhd_bin"
            if [ -z "''${DRY_RUN:-}" ]; then
              printf '%s\n' "$want_ver" > "$skhd_ver_file"
            fi
          fi
        ''
      );

      # Exec the stable binary directly so macOS TCC attributes Accessibility to
      # ~/.local/bin/skhd (not a wrapper shell). KeepAlive = { Crashed = true; }
      # restarts on crash signals but stops on skhd's normal exit(1) when
      # Accessibility permission is missing, preventing popup spam.
      launchd.agents.skhd.config = lib.mkIf isDarwin {
        KeepAlive = lib.mkForce { Crashed = true; };
        ThrottleInterval = 60;
        ProgramArguments = lib.mkForce [ stableSkhdBin ];
      };

      systemd.user.services = lib.mkIf pkgs.stdenv.hostPlatform.isLinux {
        sxhkd = {
          Unit.Description = "Simple X Hotkey Daemon";
          Service.Type = "oneshot";
          Service.Environment = "PATH=${config.home.homeDirectory}/.nix-profile/bin:/usr/bin:/bin";
          Service.ExecStart = "${lib.getExe pkgs.sxhkd} -c ${config.configPath}/homedir/.config/sxhkd/sxhkdrc";
          Install.WantedBy = [ "graphical-session.target" ];
        };
      };
    };
}
