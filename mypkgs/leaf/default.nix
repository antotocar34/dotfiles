# leaf (https://leaf.dipxsy.app): terminal reader / diff reviewer, plus its Rex plugin.
# Prebuilt release binary, so `leaf upgrade` is replaced by bumping `version` + hashes
# (from the release's SHA256SUMS: `nix hash convert --hash-algo sha256 --to sri <hex>`).
# rex-plugin.lua is what `leaf rex install` writes for this version; regenerate it on a
# bump with `env -i HOME=$(mktemp -d) PATH=/usr/bin:/bin ./leaf rex install` and copy
# $HOME/.config/rex/plugins/leaf/init.lua here.
{ lib, stdenvNoCC, fetchurl }:
let
  version = "0.20.2";
  targets = {
    aarch64-darwin = { target = "aarch64-apple-darwin"; hash = "sha256-iFLm7yoXL0KQIDtsQCvGcNq4C2WW9E2XWN4j5nTO+UA="; };
    x86_64-linux = { target = "x86_64-unknown-linux-gnu"; hash = "sha256-3RTxLLCBxnl5+jFmXF7zAcKE83/K0jge8XFdXDaNsd0="; };
  };
  t = targets.${stdenvNoCC.hostPlatform.system} or (throw "leaf: no prebuilt binary for ${stdenvNoCC.hostPlatform.system}");
in
stdenvNoCC.mkDerivation {
  pname = "leaf";
  inherit version;
  src = fetchurl {
    url = "https://github.com/DeepanshuMishraa/leaf/releases/download/v${version}/leaf-${t.target}.tar.gz";
    inherit (t) hash;
  };
  sourceRoot = ".";
  # Upstream's binary links system libs (glibc / macOS frameworks) directly; leave it as shipped.
  dontFixup = true;
  installPhase = ''
    install -Dm755 leaf $out/bin/leaf
    install -Dm644 ${./rex-plugin.lua} $out/share/rex/plugins/leaf/init.lua
  '';
  meta = {
    description = "Read papers, docs and diffs in the terminal; native Rex plugin";
    homepage = "https://leaf.dipxsy.app";
    platforms = lib.attrNames targets;
    mainProgram = "leaf";
  };
}
