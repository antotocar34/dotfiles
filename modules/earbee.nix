{
  # EarBee (transcribe music by ear), packaged in mypkgs/earbee for every desktop host.
  flake.modules.homeManager.desktop =
    { pkgs, ... }:
    {
      home.packages = [ (pkgs.callPackage ../mypkgs/earbee { }) ];
    };
}
