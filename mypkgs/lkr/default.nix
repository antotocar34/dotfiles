{ pkgs ? import <nixpkgs> {} }:
pkgs.rustPlatform.buildRustPackage {
  pname = "lkr";
  version = "1.0.0";
  src = pkgs.lib.fileset.toSource {
    root = ./.;
    fileset = pkgs.lib.fileset.unions [ ./Cargo.toml ./Cargo.lock ./src ./tests ];
  };
  cargoLock.lockFile = ./Cargo.lock;
  LKR_AGE = "${pkgs.age}/bin/age";
  LKR_RBW = "${pkgs.rbw}/bin/rbw";
  LKR_SE_BIN = pkgs.lib.optionalString pkgs.stdenv.isDarwin "${pkgs.age-plugin-se}/bin";
  nativeCheckInputs = [ pkgs.age ];
  meta.mainProgram = "lkr";
}
