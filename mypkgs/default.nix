{ pkgs, config, ... }:
let
  l = pkgs.lib;
  llm-pkg = (
    pkgs.llm.withPlugins {
      # LLM access to models by Anthropic, including the Claude series <https://github.com/simonw/llm-anthropic>
      llm-anthropic = true;
      # # Use LLM to generate and execute commands in your shell <https://github.com/simonw/llm-cmd>
      llm-cmd = true;
      # LLM plugin to access Google's Gemini family of models <https://github.com/simonw/llm-gemini>
      llm-gemini = true;
    }
  );
  secretsAvailable = (l.attrByPath [ "age" ] false config) != false;
  specialOptionalString = cond: string: if cond then string else "/dev/null";
  geminiApiKey = l.attrByPath [ "age" "secrets" "gemini-api-key" "path" ] "" config;
in
{
  rclone-backup = (
    pkgs.writeShellScriptBin "rclone-backup" ''
      ${l.getExe pkgs.rclone} "$@" --filter-from ${../homedir/.config/rclone/exclude_list.txt}
    ''
  );

  ask = pkgs.writeShellApplication {
    name = "ask";
    runtimeInputs = [ llm-pkg ];
    text = builtins.readFile ./ask.sh;
    runtimeEnv = {
      LLM_GEMINI_KEY_FILE = (specialOptionalString secretsAvailable "${geminiApiKey}");
    };
    excludeShellChecks = [ "SC2016" ];
  };

  # GitHub Copilot CLI at the version pinned in copilot-cli.json (bump: `just copilot-bump`).
  # Reuses nixpkgs' build recipe, which lags upstream releases. License is dropped from meta
  # so it builds without NIXPKGS_ALLOW_UNFREE (worker-bee switches are pure); it is unfree.
  copilot-cli =
    let
      pin = l.importJSON ./copilot-cli.json;
      system = pkgs.stdenv.hostPlatform.system;
    in
    pkgs.github-copilot-cli.overrideAttrs (old: {
      version = pin.version;
      src = pkgs.fetchurl {
        url = "https://github.com/github/copilot-cli/releases/download/v${pin.version}/github-copilot-${pin.version}-${
          if pkgs.stdenv.hostPlatform.isDarwin then "darwin" else "linux"
        }-${if pkgs.stdenv.hostPlatform.isAarch64 then "arm64" else "x64"}.tgz";
        hash = pin.hashes.${system} or (throw "copilot-cli: no hash for ${system}");
      };
      meta = removeAttrs old.meta [ "license" ];
    });

  # copilot, rex and tmux are taken from PATH so the user's installed versions are used.
  copilot-sessions = pkgs.writeShellApplication {
    name = "copilot-sessions";
    runtimeInputs = with pkgs; [ coreutils gnused gawk python3 ];
    text = builtins.replaceStrings
      [ "@SUBAGENT_EXPORT@" ]
      [ "${./copilot-subagent-export.py}" ]
      (builtins.readFile ./copilot-sessions.sh);
  };
}
