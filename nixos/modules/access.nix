{
  flake.modules.nixos.access = {
    # Sudo only: do not trust SSH login keys or user-writable authorized_keys.
    environment.etc."sudo-biometric/antoine".source = ../sudo-mbp16.pub;
    security.pam = {
      rssh = {
        enable = true;
        settings.auth_key_file = "/etc/sudo-biometric/$ruser";
      };
      services.sudo.rssh = true;
    };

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
