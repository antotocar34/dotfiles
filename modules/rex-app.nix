{
  # Rex.app (macOS) preferences and keyboard shortcuts. The rex CLI config
  # (~/.config/rex/init.lua) lives in hosts/macbookpro.nix; the worker-bee server
  # pairing is in private/modules/rex-app-work.nix.
  flake.modules.homeManager.desktop =
    { config, lib, pkgs, ... }:
    let
      shortcuts = pkgs.writeText "rex-shortcuts.json" (
        builtins.toJSON {
          version = 1;
          migrations = [ "bracket-characters" ];
          layer = {
            name = "settings";
            bindings = [
              {
                action = "session.rename";
                keys = [ "shift+cmd+r" ];
                source = "settings";
              }
            ];
          };
        }
      );
    in
    lib.mkIf pkgs.stdenv.hostPlatform.isDarwin {
      # `defaults import` merges, so Rex's own state keys (window frames, last session,
      # activity alerts) are left alone.
      targets.darwin.defaults."com.superlogical.rex" = {
        "Workspace.appearance" = "dark";
        "Workspace.interfaceStyle" = "useTheme";
        "Workspace.darkThemeID" = "cobalt-foundry";
        "Workspace.lightThemeID" = "merino-light";
        "Workspace.appIcon" = "default";
        "Workspace.activityGrouping" = "priority";
        "Workspace.playsProgramActivitySounds" = false;
        "SUAutomaticallyUpdate" = true;
        "SUEnableAutomaticChecks" = true;
        # Skip first-run onboarding and the one-off shortcut prompts on a fresh machine.
        "Onboarding.firstRun" = "done";
        "Shortcuts.newSessionSwapPrompt" = "asked";
        "Shortcuts.tabMoveArrowsPrompt" = "asked";
      };

      # Rex's settings UI rewrites shortcuts.json, so install a writable copy instead of a
      # store symlink. Tracked bindings win on switch: copy UI changes back into this file.
      home.activation.rexShortcuts = lib.hm.dag.entryAfter [ "writeBoundary" ] ''
        dest="${config.home.homeDirectory}/Library/Application Support/com.superlogical.rex/Shortcuts/shortcuts.json"
        if ! ${pkgs.jq}/bin/jq -e --slurpfile want ${shortcuts} '. == $want[0]' "$dest" >/dev/null 2>&1; then
          run mkdir -p "$(dirname "$dest")"
          run install -m 644 ${shortcuts} "$dest"
        fi
      '';
    };
}
