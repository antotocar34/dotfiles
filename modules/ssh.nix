{
  flake.modules.homeManager.cli = {
    programs.ssh = {
      enable = true;
      enableDefaultConfig = false;
      settings = {
        "website" = {
          user = "git";
          port = 22;
          hostname = "github.com";
          host = "github.com-antoinecarnec";
          # identityFile = "~/.ssh/website";
        };
        "github" = {
          user = "git";
          port = 22;
          hostname = "github.com";
          host = "github.com";
        };
      };
      includes = [ "tmp_config" ];
    };

  };
}
