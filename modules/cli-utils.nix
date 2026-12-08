{
  flake.modules.homeManager.cli-linux =
    { pkgs, lib, ... }:
    {

      home = lib.mkIf pkgs.stdenv.hostPlatform.isLinux ({
        aliases = {
          "open" = "mimeo";
          "sys" = "systemctl --user";
          "jnl" = "journalctl --user";
        };

        packages = with pkgs; [
          psmisc # pstree and the like
          tdrop # Toggle terminal
          xclip # clipboard cli
          cntr # Nix build debugging helper
          mimeo
          bashmount # needs cryptsetup, Linux-only
        ];
      });
    };

  flake.modules.homeManager.cli =
    {
      inputs,
      config,
      pkgs,
      lib,
      myLib,
      ...
    }:
    let
      # system = pkgs.stdenv.hostPlatform.system;
      mypkgs = import ../mypkgs { inherit pkgs config; };
      cliPackages = with pkgs; [
        (llm.withPlugins {
          llm-anthropic = true;
          llm-cmd = true;
          llm-gemini = true;
        })
        ripgrep
        fd
        fzf
        dust
        duf
        tldr
        rdfind
        tree
        cloc
        trash-cli
        yt-dlp
        age
        pwgen
        unzip
        borgbackup
        bottom
        httpie
        rclone
        # mypkgs.rclone-backup
        mypkgs.ask
        mypkgs.copilot-sessions
        mypkgs.copilot-cli # pinned in mypkgs/copilot-cli.json; bump with `just copilot-bump`
        jq
        just
        pirate-get
        libgen-cli
        cachix
        magic-wormhole
        cmus
        vifm
        htop
        btop

        # Python
        uv

        # LaTeX (fetches packages on demand)
        tectonic
      ];
    in
    {

      home.packages = cliPackages;

      # Compact CPU + memory view for the rex-sysmon dashboard panes (`btop -c`).
      # Read-only (nix store), so never save on exit.
      xdg.configFile."btop/dashboard.conf".text = ''
        shown_boxes = "cpu mem"
        update_ms = 1500
        save_config_on_exit = false
        theme_background = false
        rounded_corners = true
        cpu_single_graph = false
        show_uptime = true
        check_temp = false
        mem_graphs = true
        show_swap = true
        show_disks = false
      '';

      home.sessionVariables = {
        FZF_DEFAULT_COMMAND = ''
          ag --hidden --ignore .cache --ignore .git --ignore .vim --ignore .local -l -g ""
        '';
      };

      programs = {

        # Global ripgrep config (also read by Copilot CLI's grep tool, which runs ripgrep):
        # cap long lines and skip huge files so one match in a 60 MB single-line JSON
        # can't flood the output. `rg -M 0` lifts the line cap for a single search.
        ripgrep = {
          enable = true;
          arguments = [
            "--max-columns=300"
            "--max-columns-preview"
            "--max-filesize=20M"
          ];
        };

        # hm-session-vars is sourced once per login, so already-running tmux servers
        # would otherwise miss RIPGREP_CONFIG_PATH.
        bash.initExtra = ''
          export RIPGREP_CONFIG_PATH="${config.home.sessionVariables.RIPGREP_CONFIG_PATH}"
        '';

        bat = {
          enable = true;
          config.theme = "Nord";
        };

        tmux = {
          enable = true;
          baseIndex = 1;
          escapeTime = 1;
          keyMode = "vi";
          newSession = true;
          shortcut = "k";
          shell = "${pkgs.bash}/bin/bash";
          extraConfig = builtins.readFile ../homedir/.tmux.conf;
        };

        fzf = {
          enable = true;
          enableBashIntegration = true;
          historyWidget.command = "";
          
        };

        atuin =
          let
            inherit (myLib) getSecret;
            key_path = getSecret config "atuin_key";
            session_path = getSecret config "atuin_session";
            hasSecrets =
              !builtins.elem "/dev/null" [
                key_path
                session_path
              ];
          in
          {
            # enable = true;
            enable = hasSecrets;
            enableBashIntegration = true;
            flags = [ "--disable-up-arrow" ];
            settings = {
              auto_sync = true;
              sync_frequency = "30m";
              history_filter = [
                "^(echo|cat).+base64.+"
                "^(rm|z|cd|ls|man|cat|grep|which) .*"
              ];
              show_tabs = false;
              style = "compact";
              inherit key_path session_path;
              # Key needs to be kept in base64 encoding?
            };
          };
      };
    };

}
