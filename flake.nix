{
  description = "home configuration flake";

  nixConfig.extra-substituters = [ "https://antoinecarnec.cachix.org/" ];
  nixConfig.extra-trusted-public-keys = [
    "antoinecarnec.cachix.org-1:wQ75D1HEpoDPkzyOIIXJQk3nQRVMwE0NaQi/lPVlE7E="
  ];

  inputs = {
    self.submodules = true;

    nixpkgs.url = "github:nixos/nixpkgs/nixos-unstable";

    direnv-instant = {
      url = "github:Mic92/direnv-instant";
      inputs.nixpkgs.follows = "nixpkgs";
      inputs.flake-parts.follows = "flake-parts";
    };

    # Couldn't quite get this to work
    # determinate-nix.url = "github:DeterminateSystems/nix-src";
    # determinate-nix.inputs.nixpkgs.follows = "nixpkgs";
    # determinate-nix.inputs.flake-parts.follows = "flake-parts";

    flake-compat.url = "github:NixOS/flake-compat";
    flake-parts.url = "github:hercules-ci/flake-parts";
    import-tree.url = "github:vic/import-tree";

    acpkgs.url = "github:antotocar34/acpkgs";
    # acpkgs.nixpkgs.follows = "nixpkgs"; # setting this means that acpkgs might not hit the cachix binary cache

    home-manager = {
      url = "github:nix-community/home-manager/master";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    my-neovim = {
      url = "github:antotocar34/nvim-nix/nixCats";
    };

    agenix = {
      url = "github:ryantm/agenix";
      inputs.nixpkgs.follows = "nixpkgs";
      inputs.home-manager.follows = "home-manager";
    };

    agefs = {
      url = "github:andre4ik3/agefs";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # This captures my plasma settings
    plasma-manager.url = "github:nix-community/plasma-manager";
    plasma-manager.inputs.nixpkgs.follows = "nixpkgs";
    plasma-manager.inputs.home-manager.follows = "home-manager";

    nix-index-database.url = "github:nix-community/nix-index-database";
    nix-index-database.inputs.nixpkgs.follows = "nixpkgs";

    nixgl.url = "github:guibou/nixGL";
    nixgl.inputs.nixpkgs.follows = "nixpkgs";

    # Rex terminal multiplexer (the macOS app ships its own CLI; worker-bee runs the server from this).
    rex.url = "https://pkgs.superlogical.com/rex/nix/stable.tar.gz";

    # Fast Nix evaluator used by `just switch`. No nixpkgs.follows, so it hits cache.numtide.com.
    iets.url = "github:numtide/iets";

    monaco-nf.url = "github:thep0y/monaco-nerd-font";
    monaco-nf.inputs.nixpkgs.follows = "nixpkgs";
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
        # "x86_64-darwin"
      ];

      imports = [
        (inputs.import-tree ./modules)
      ];

      perSystem =
        { system, ... }:
        let
          pkgs = nixpkgs.legacyPackages.${system};
        in
        {
          devShells.default = pkgs.callPackage ./shell.nix { };
        };
    };
}
