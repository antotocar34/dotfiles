{
  flake.modules.nixos.access = {
    services.openssh = {
      enable = true;
      settings = {
        PasswordAuthentication = false;
        KbdInteractiveAuthentication = false;
        PermitRootLogin = "no";
      };
    };
    users.users.antoine = {
      isNormalUser = true;
      linger = true;
      extraGroups = [ "wheel" "networkmanager" "audio" ];
      openssh.authorizedKeys.keyFiles = [ ../laptop.pub ];
    };
  };
}
