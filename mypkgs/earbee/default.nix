# EarBee (https://github.com/wiktor-rocks/earbee): Electron app for transcribing music by ear.
# Not in nixpkgs, so this repackages the upstream release builds. Bump `version` and refresh
# the hashes with `nix store prefetch-file <release asset url>`. Models are downloaded by the
# app on first use (into its own app-data dir), not at build time.
{ lib, stdenvNoCC, fetchurl, _7zz, appimageTools, makeWrapper }:
let
  pname = "earbee";
  version = "0.4.1";
  assets = {
    aarch64-darwin = { file = "EarBee-${version}-mac-arm64.dmg"; hash = "sha256-Sapo/Q3StdIveeq7jvNkifva9gMTMD3eFFQzZ3YExl8="; };
    x86_64-darwin = { file = "EarBee-${version}-mac-x64.dmg"; hash = "sha256-AXE3yNmevZZNBoVXqKIPz2Te9MRwX9EkqWj6XKKGJbA="; };
    x86_64-linux = { file = "EarBee-${version}-linux-x86_64.AppImage"; hash = "sha256-ABRWmzR6Ed+bgFzC8Coma+9RqtKJAnFqt7GgAjyqXss="; };
  };
  system = stdenvNoCC.hostPlatform.system;
  asset = assets.${system} or (throw "earbee: no release build for ${system}");
  src = fetchurl {
    url = "https://github.com/wiktor-rocks/earbee/releases/download/v${version}/${asset.file}";
    inherit (asset) hash;
  };
  meta = {
    description = "Transcribe music by ear";
    homepage = "https://github.com/wiktor-rocks/earbee";
    license = lib.licenses.mit;
    sourceProvenance = [ lib.sourceTypes.binaryNativeCode ];
    platforms = lib.attrNames assets;
    mainProgram = "earbee";
  };

  darwin = stdenvNoCC.mkDerivation {
    inherit pname version src meta;
    # The DMG may be APFS, which undmg can't read; 7-Zip can.
    nativeBuildInputs = [ _7zz makeWrapper ];
    unpackPhase = ''
      runHook preUnpack
      7zz x -snld "$src" -o"$PWD/dmg" >/dev/null
      # 7-Zip writes the DMG's xattrs (code signatures of some .pak files) out as
      # "file:com.apple.*" files; the store can't keep xattrs, so drop them.
      find dmg -name '*:com.apple.*' -delete
      runHook postUnpack
    '';
    sourceRoot = ".";
    # Leave the signed bundle exactly as shipped.
    dontFixup = true;
    installPhase = ''
      runHook preInstall
      mkdir -p $out/Applications
      cp -R "$(find dmg -maxdepth 2 -name 'EarBee.app' -type d | head -1)" $out/Applications/
      makeWrapper $out/Applications/EarBee.app/Contents/MacOS/EarBee $out/bin/earbee
      runHook postInstall
    '';
  };

  linux =
    let
      contents = appimageTools.extract { inherit pname version src; };
    in
    appimageTools.wrapType2 {
      inherit pname version src meta;
      extraInstallCommands = ''
        desktop=$(find ${contents} -maxdepth 1 -name '*.desktop' | head -1)
        install -Dm444 "$desktop" $out/share/applications/earbee.desktop
        substituteInPlace $out/share/applications/earbee.desktop \
          --replace-quiet 'Exec=AppRun' 'Exec=earbee'
        sed -i -E 's|^Exec=[^ ]+|Exec=earbee|' $out/share/applications/earbee.desktop
        if [ -d ${contents}/usr/share/icons ]; then
          mkdir -p $out/share
          cp -r ${contents}/usr/share/icons $out/share/
        fi
      '';
    };
in
if stdenvNoCC.hostPlatform.isDarwin then darwin else linux
