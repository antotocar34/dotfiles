{
  config,
  inputs,
  lib,
  ...
}:
let
  mkHomeConfiguration = import ./_mkHomeConfiguration.nix { inherit config inputs; };
  # Personal 16" MacBook Pro 2019 (MacBookPro16,1): Intel i9 + T2 chip, so x86_64-darwin
  # on the nixpkgs 26.05 channel (see _mkHomeConfiguration.nix).
  hostname = "mbp16";
  # Fixed home-LAN address; `pin-lan-ip` below makes macOS keep it. Other hosts reach it as
  # `ssh mbp16` (private/modules/ssh.nix).
  lanIp = "192.168.0.36";
  configuration = mkHomeConfiguration {
    user = "antoine";
    inherit hostname;
    system = "x86_64-darwin";
    symbol = "μ";
    homeManagerModules = [
      "base"
      "cli"
      "desktop"
      "secrets"
      hostname
    ];
    isDesktop = true;
    isNixos = false;
    extras = { inherit lanIp; };
  };
in
lib.recursiveUpdate configuration {
  flake.modules.homeManager.${hostname} =
    {
      host,
      lib,
      pkgs,
      ...
    }:
    {
      # Secure Enclave (T2) age key with no prompt, made with
      # `age-plugin-se keygen --access-control=none -o ~/.ssh/age_se_no_pass`.
      age.identityPaths = [ "${host.homedir}/.ssh/age_se_no_pass" ];

      # home-manager master vs nixpkgs 26.05: its nushell hook needs fzf >= 0.73 (nushell unused).
      programs.fzf.enableNushellIntegration = false;

      # The laptop's rbw key is bound to its own Secure Enclave; this one is bound to the T2's.
      age.secrets.rbw_key.file = lib.mkForce ../private/_secrets/base_secrets/rbw_mbp16_touchid_age_key.age;

      # Machine-bound SSH key: non-exportable Secure Enclave key with no prompt, made with
      # `sc_auth create-ctk-identity -l ssh-mbp16 -k p-256-ne -t none`, handle fetched with
      # `ssh-keygen -w /usr/lib/ssh-keychain.dylib -K` -> ~/.ssh/se_ssh.
      # Registered on: dotfiles-private (read-only deploy key).
      home.sessionVariables.SSH_SK_PROVIDER = "/usr/lib/ssh-keychain.dylib";
      programs.ssh.settings =
        let
          se = "~/.ssh/se_ssh";
        in
        {
          "*" = {
            identityFile = se;
            SecurityKeyProvider = "/usr/lib/ssh-keychain.dylib";
          };
          "github" = {
            identityFile = se;
            identitiesOnly = true;
          };
        };

      # `pin-lan-ip`: keep ${host.extras.lanIp} on Wi-Fi (manual address, router and DNS still
      # from DHCP), so `ssh mbp16` keeps working. Needs sudo; run once, and again after
      # joining a new network. `pin-lan-ip --undo` goes back to plain DHCP.
      home.packages = [
        (pkgs.writeShellScriptBin "pin-lan-ip" ''
          set -euo pipefail
          if [ "''${1:-}" = --undo ]; then
            exec sudo /usr/sbin/networksetup -setdhcp Wi-Fi
          fi
          sudo /usr/sbin/networksetup -setmanualwithdhcprouter Wi-Fi ${host.extras.lanIp}
          # Wi-Fi reconfigures for a few seconds; wait until the address is back.
          for _ in $(seq 30); do /usr/sbin/ipconfig getifaddr en0 >/dev/null && break; sleep 1; done
          /usr/sbin/ipconfig getifaddr en0
        '')
      ];
    };
}
