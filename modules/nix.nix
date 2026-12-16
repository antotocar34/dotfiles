{ ... }:
{
  flake.modules.homeManager.cli =
    {
      inputs,
      host,
      pkgs,
      lib,
      system,
      ...
    }@args:
    {
      home.sessionVariables =
        let
          inherit (lib.strings) join;
          # Not ${pkgs.path}: interpolating that path value makes iets re-hash all of nixpkgs
          # (~100 s) every eval. The input's outPath is the same store path, with GC context.
          nixpkgs = "nixpkgs=${inputs.nixpkgs.outPath}";
          home-manager = "home-manager=${inputs.home-manager.outPath}";
          # acpkgs="acpkgs=${inputs.acpkgs.outPath}"; Need to add flake-compat
          configFlake = "config-flake=${./..}"; # options don't work because of flake-parts
          # select="select=${inputs.nix-select.packages.${system}.default}";
        in
        {
          NIX_PATH = join ":" [
            nixpkgs
            home-manager
            configFlake
          ];
        };

      home.packages = [
        pkgs.nix-output-monitor
      ]
      # Fast Rust Nix evaluator; `just switch` uses it to build the generation
      ++ lib.optional (inputs.iets.packages.${system} ? default) inputs.iets.packages.${system}.default;

      nix = lib.mkIf (!host.isNixos) {
        package = pkgs.nix;
        # TODO: Couldn't make this work well
        # package =
        # if !pkgs.stdenv.hostPlatform.isDarwin
        #   then pkgs.nix
        #   else inputs.determinate-nix.packages.${system}.nix; # TODO can I replace this with determinate nix when necessary?
        settings = {
          # Better defaults
          experimental-features = [
            "nix-command"
            "flakes"
            "pipe-operators"
          ];
          warn-dirty = false;
          log-lines = 25;
          sandbox = "relaxed";
          build-use-sandbox = "true";
          min-free = 128000000;
          max-free = 1000000000;
          max-jobs = "auto";
          auto-optimise-store = true;
          fallback = true;
          keep-outputs = true;
          # flake.nix nixConfig is ignored (accept-flake-config = false), so the acpkgs cache must be set here.
          extra-substituters = [
            "https://cache.numtide.com"
            "https://antoinecarnec.cachix.org"
          ];
          extra-trusted-public-keys = [
            "niks3.numtide.com-1:DTx8wZduET09hRmMtKdQDxNNthLQETkc/yaX7M4qK0g="
            "antoinecarnec.cachix.org-1:wQ75D1HEpoDPkzyOIIXJQk3nQRVMwE0NaQi/lPVlE7E="
          ];
        };
        registry = {
          nixpkgs.flake = inputs.nixpkgs;
          acpkgs.flake = inputs.acpkgs;
          home-manager.flake = inputs.home-manager;
        };
        extraOptions = ''
          !include ${host.homedir}/.config/nix/github-auth-token.conf
        '';
      };
    };
}
