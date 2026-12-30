{ config, inputs }:
{
  user,
  hostname,
  system,
  symbol,
  homeManagerModules,
  isDesktop ? true,
  isNixos ? false,
  extras ? { },
}:
let
  lib = inputs.nixpkgs.lib;
  isDarwin = lib.strings.hasInfix "darwin" system;

  # Intel Macs: nixos-unstable no longer evaluates for x86_64-darwin, so use the 26.05
  # channel and rebuild the per-system packages of inputs that pin unstable (or don't list
  # x86_64-darwin) against it. Modules must take `inputs` from their module arguments (not
  # the flake-parts ones) to see these.
  isIntelMac = system == "x86_64-darwin";
  nixpkgsInput = if isIntelMac then inputs.nixpkgs-x86_64-darwin else inputs.nixpkgs;
  pkgs = import nixpkgsInput {
    inherit system;
    config = lib.optionalAttrs isIntelMac { allowDeprecatedx86_64Darwin = true; };
    overlays = lib.optionals isIntelMac [
      (_final: prev: {
        # Backport age (1.4.0+) from nixos-unstable onto frozen nixpkgs-26.05-darwin.
        age = prev.callPackage "${inputs.nixpkgs}/pkgs/by-name/ag/age/package.nix" { };
      })
    ];
  };
  withPackages = input: packages: input // { packages = input.packages // { ${system} = packages; }; };
  hostInputs =
    if isIntelMac then
      inputs
      // {
        nixpkgs = inputs.nixpkgs-x86_64-darwin;
        agenix = withPackages inputs.agenix {
          agenix = pkgs.callPackage "${inputs.agenix}/pkgs/agenix.nix" { };
        };
        # nixCats packages can be rebuilt for another nixpkgs/system with .override.
        my-neovim = withPackages inputs.my-neovim {
          nvim = inputs.my-neovim.packages.aarch64-darwin.nvim.override {
            nixpkgs = nixpkgsInput;
            inherit system;
          };
        };
        iets = withPackages inputs.iets { }; # no x86_64-darwin build; `just switch` falls back to home-manager
      }
    else
      inputs;
  acpkgs =
    if isIntelMac then
      import "${inputs.acpkgs}/acpkgs" { } pkgs
    else
      inputs.acpkgs.packages.${system};
in
{
  hosts.${hostname} = {
    inherit
      user
      hostname
      isNixos
      isDesktop
      ;
    homedir = if isDarwin then "/Users/${user}" else "/home/${user}";
    extras = extras // {
      inherit symbol;
    };
  };

  flake.homeConfigurations.${hostname} =
    let
      homeManagerCfg = config.flake.modules.homeManager;
    in
    inputs.home-manager.lib.homeManagerConfiguration {

      inherit pkgs;

      modules =
        let
          moduleAttrs = lib.filterAttrs (name: _: lib.elem name homeManagerModules) homeManagerCfg;
        in
        lib.attrValues moduleAttrs;

      extraSpecialArgs = {
        host = config.hosts.${hostname};
        info = config.info;
        myLib = config.flake.lib;
        inputs = hostInputs;
        inherit system pkgs acpkgs;
      };
    };
}
