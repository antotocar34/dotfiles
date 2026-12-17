{
  flake.modules.nixos.network = {
    networking.networkmanager.enable = true;
    services.avahi = {
      enable = true;
      openFirewall = true;
      publish.enable = true;
      publish.addresses = true;
    };
  };
}
