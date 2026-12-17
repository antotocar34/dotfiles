# Home Manager dotfiles

`flake.nix` imports `modules/` with flake-parts and import-tree. Feature files
contribute to `flake.modules.homeManager`; `modules/hosts/_mkHomeConfiguration.nix`
selects the modules listed by each host and exports `homeConfigurations`.

- Use `git submodule update --init` for `modules/private` (requires access).
- Track new modules in Git before flake evaluation.
- Evaluate without activating: `NIXPKGS_ALLOW_UNFREE=1 nix eval --impure --raw ".#homeConfigurations.$HOSTNAME.activationPackage.drvPath"`.
- `just switch` activates the current hostname using iets with a Home Manager fallback.
- `modules/home.nix` links files out of the store. Keep the checkout at
  `~/.config/dotfiles` so its `homedir/` targets resolve.
- `mbp16` is Intel macOS on the legacy Darwin package set. `mbp16-linux`
  is the same hardware running NixOS. Its dendritic OS flake lives in `nixos/`
  with a separate lock to preserve the tested T2 kernel and firmware. On Linux,
  run `sudo nixos-rebuild switch --flake ~/.config/dotfiles/nixos#mbp16-linux`.
  Get host-specific inputs from the Home Manager
  module arguments, not the outer flake-parts scope.
