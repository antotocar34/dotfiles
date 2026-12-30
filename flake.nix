{
  description = "home configuration flake";

  nixConfig.extra-substituters = [ "https://antoinecarnec.cachix.org/" ];
  nixConfig.extra-trusted-public-keys = [
    "antoinecarnec.cachix.org-1:wQ75D1HEpoDPkzyOIIXJQk3nQRVMwE0NaQi/lPVlE7E="
  ];

  inputs = {
    self.submodules = true;

    nixpkgs.url = "github:nixos/nixpkgs/nixos-unstable";

    # nixos-unstable dropped x86_64-darwin (Intel Macs) after 26.05, the last release that
    # builds it (security support until ~2026-12-31). Intel hosts (mbp16) use this instead;
    # see hosts/_mkHomeConfiguration.nix.
    nixpkgs-x86_64-darwin.url = "github:nixos/nixpkgs/nixpkgs-26.05-darwin";

    direnv-instant = {
      url = "github:Mic92/direnv-instant";
      inputs.nixpkgs.follows = "nixpkgs";
      inputs.flake-parts.follows = "flake-parts";
    };

    # Couldn't quite get this to work
    # determinate-nix.url = "github:DeterminateSystems/nix-src";
    # determinate-nix.inputs.nixpkgs.follows = "nixpkgs";
    # determinate-nix.inputs.flake-parts.follows = "flake-parts";

    flake-parts.url = "github:hercules-ci/flake-parts";
    import-tree.url = "github:vic/import-tree";

    acpkgs.url = "github:antotocar34/acpkgs";
    # acpkgs.nixpkgs.follows = "nixpkgs"; # setting this means that acpkgs might not hit the cachix binary cache

    home-manager = {
      url = "github:nix-community/home-manager/master";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    my-neovim = {
      # nixCats neovim (dev in ~/non-work/nvim-nix; portable copy ~/.test/nvim-nix pushed to master)
      url = "github:antotocar34/nvim-nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    agenix = {
      url = "github:ryantm/agenix";
      inputs.nixpkgs.follows = "nixpkgs";
      inputs.home-manager.follows = "home-manager";
      inputs.darwin.follows = ""; # nix-darwin, unused
      inputs.systems.follows = "acpkgs/flake-utils/systems";
    };

    agefs = {
      url = "github:andre4ik3/agefs";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    nix-index-database.url = "github:nix-community/nix-index-database";
    nix-index-database.inputs.nixpkgs.follows = "nixpkgs";

    nixgl.url = "github:guibou/nixGL";
    nixgl.inputs.nixpkgs.follows = "nixpkgs";
    nixgl.inputs.flake-utils.follows = "acpkgs/flake-utils";

    # Rex terminal multiplexer (the macOS app ships its own CLI; worker-bee runs the server from this).
    rex.url = "https://pkgs.superlogical.com/rex/nix/stable.tar.gz";

    # Fast Nix evaluator used by `just switch`. No nixpkgs.follows, so it hits cache.numtide.com.
    # TODO: switch to pkgs.iets (and drop this input + the numtide cache) once nixos-unstable has it
    # (added to nixpkgs master 2026-12-03; channel was still at 2026-12-01 on 2026-12-08).
    iets.url = "github:numtide/iets";
  };

  outputs =
    inputs@{
      self,
      flake-parts,
      nixpkgs,
      ...
    }:
    flake-parts.lib.mkFlake { inherit inputs; } {

      systems = [
        # "aarch64-linux"
        "x86_64-linux"
        "aarch64-darwin"
        "x86_64-darwin"
      ];

      imports = [
        (inputs.import-tree ./modules)
      ];

      perSystem =
        { system, ... }:
        let
          pkgs =
            if system == "x86_64-darwin" then
              import inputs.nixpkgs-x86_64-darwin {
                inherit system;
                config.allowDeprecatedx86_64Darwin = true;
                overlays = [
                  (_final: prev: {
                    # Backport age (1.4.0+) from nixos-unstable onto frozen nixpkgs-26.05-darwin.
                    age = prev.callPackage "${inputs.nixpkgs}/pkgs/by-name/ag/age/package.nix" { };
                  })
                ];
              }
            else
              nixpkgs.legacyPackages.${system};
        in
        {
          # flake-parts' default pkgs is nixpkgs.legacyPackages.${system}, which throws on x86_64-darwin.
          _module.args.pkgs = pkgs;
          devShells.default = pkgs.callPackage ./shell.nix { };
        };
    };
}
