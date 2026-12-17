{
  inputs = {
    t2.url = "github:t2linux/nixos-t2-iso";
    jovian = {
      url = "github:Jovian-Experiments/Jovian-NixOS";
      flake = false;
    };
    firmware-src = {
      url = "github:NixOS/nixos-hardware";
      flake = false;
    };
    flake-parts.url = "github:hercules-ci/flake-parts/17c9d6cdfc60c64f4ee8d306f9bc0b4ccb51481e";
    import-tree.url = "github:vic/import-tree/d321337efd0f23a9eb14a42adb7b2c29313ab274";
  };

  outputs = inputs: inputs.flake-parts.lib.mkFlake { inherit inputs; } {
    systems = [ "x86_64-linux" ];
    imports = [
      inputs.flake-parts.flakeModules.modules
      (inputs.import-tree ./modules)
    ];
  };
}
