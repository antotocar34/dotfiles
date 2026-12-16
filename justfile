_default:
    @just --list

# start from zero. The private submodule is fetched over SSH, so first give the
# machine a machine-bound key registered on GitHub (Secure Enclave: see
# hosts/macbookpro.nix; TPM: see private/modules/work-server.nix).
bootstrap: install_nix develop switch

# get in a shell with home manager and rbw
develop:
    nix --extra-experimental-features nix-command --extra-experimental-features flakes develop .

switch:
    #!/usr/bin/env bash
    # Same as `home-manager switch -b old_version --impure --flake .#$HOSTNAME`, but
    # evaluates/builds with iets (~4x faster eval than nix). Falls back to
    # home-manager if iets is missing or fails (e.g. first bootstrap).
    set -uo pipefail
    export NIXPKGS_ALLOW_UNFREE=1
    hm() { home-manager switch -b old_version --impure --flake .#$HOSTNAME \
             --option extra-substituters "https://cache.numtide.com https://antoinecarnec.cachix.org" \
             --option extra-trusted-public-keys "niks3.numtide.com-1:DTx8wZduET09hRmMtKdQDxNNthLQETkc/yaX7M4qK0g= antoinecarnec.cachix.org-1:wQ75D1HEpoDPkzyOIIXJQk3nQRVMwE0NaQi/lPVlE7E="; }
    command -v iets >/dev/null || { echo "iets not found; using home-manager" >&2; hm; exit; }
    work=$(mktemp -d); trap 'rm -rf "$work"' EXIT
    # iets' git cache uses bare repos, which safe.bareRepository=explicit blocks
    if ! GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=safe.bareRepository GIT_CONFIG_VALUE_0=all \
         iets build --impure -o "$work/generation" ".#homeConfigurations.$HOSTNAME.activationPackage" >/dev/null; then
        echo "iets build failed; falling back to home-manager" >&2; hm; exit
    fi
    gen=$(readlink -f "$work/generation")
    nix-env --profile "${XDG_STATE_HOME:-$HOME/.local/state}/nix/profiles/home-manager" --set "$gen"
    HOME_MANAGER_BACKUP_EXT=old_version "$gen/activate" --driver-version 1
    # @just diff || exit 0

build:
    #!/usr/bin/env bash
    ARG=$(printf '%s\n' '{"x1carbon":"x1carbon","LONLTMC773WR0":"LONLTMC773WR0"}' \
    | jq --exit-status -r --arg h "$HOSTNAME" '.[$h]? // empty' \
    || echo "server")
    NIXPKGS_ALLOW_UNFREE=1 home-manager build -b old_version --flake .#$HOSTNAME

install_nix:
    #!/usr/bin/env bash
    set -euo pipefail
    # The latest installer has no Intel Mac build (dropped in Nix 2.36); 2.35.3 is the last one.
    url=https://nixos.org/nix/install
    [ "$(uname -sm)" = "Darwin x86_64" ] && url=https://releases.nixos.org/nix/nix-2.35.3/install
    conf=$(mktemp)
    printf 'trusted-users = root %s\nexperimental-features = nix-command flakes\n' "$(whoami)" > "$conf"
    sh <(curl -L "$url") --daemon --nix-extra-conf-file "$conf"

update_input:
    #!/usr/bin/env bash
    inputs=$(nix flake metadata --json | jq .locks.nodes.root.inputs | jq -r 'keys[]' | fzf --multi)
    readarray -t inputArray <<<"$inputs"
    nix flake update ${inputArray[@]}


diff:
    home-manager generations | grep -oE "/nix/store/.*home-manager-generation" | head -2 | tac | xargs -n 2 nix run nixpkgs#nvd diff

b:
   @just build

push_secrets:
   git submodule foreach just update
   nix flake update private-secrets

initialise_submodule:
  git submodule update --init --recursive

update_secrets:
   git submodule foreach just force_update
   nix flake update dotfiles-private

test_secrets:
   git submodule foreach just force_update
   nix flake update dotfiles-private
   just build

commit:
  git commit -m "$(git diff --staged | ask -n 'write me a one sentence commit message for these changes')"

show_nixpkgs_version:
  @jq -r '.nodes.nixpkgs.locked.rev' flake.lock

REPL_NIX_EXPRESSION := '''
hostname:
let 
  flake = (builtins.getFlake \"$PWD\");
  pkgs = import <nixpkgs> {};
  lib = pkgs.lib;
  config = flake.outputs.homeConfigurations.\${hostname}.config;
  options = flake.outputs.homeConfigurations.\${hostname}.options;
in
(
flake // { inherit pkgs lib config options flake; }
)
'''

repl:
  nix repl --expr "({{REPL_NIX_EXPRESSION}}) \"$HOSTNAME\""


populate_server:
  echo $(whoami) > modules/hosts/.server.user
  echo $(hostname) > modules/hosts/.server.hostname

debug_agenix:
    #!/usr/bin/env bash
    set -uo pipefail

    SECRETS_DIR="modules/private/_secrets"

    echo "=== Age Plugins ==="
    for plugin in age-plugin-se age-plugin-pwmgr; do
      if command -v "$plugin" &>/dev/null; then
        echo "  ✓ $plugin ($(which "$plugin"))"
      else
        echo "  ✗ $plugin (not in PATH)"
      fi
    done

    echo ""
    echo "=== Identity Files ==="
    # Paths configured in macbookpro.nix / macbookpro host module
    CONFIGURED=(
      "$HOME/.ssh/age.mac.noauth"
      "$HOME/.ssh/age_se_no_pass"
    )
    for path in "${CONFIGURED[@]}"; do
      if [ -f "$path" ]; then
        pubkey=$(age-keygen -y "$path" 2>/dev/null || echo "(plugin key — needs hardware)")
        echo "  ✓ $path"
        echo "    pub: $pubkey"
      else
        echo "  ✗ $path (MISSING)"
      fi
    done

    echo ""
    echo "Other age* files in ~/.ssh/:"
    shopt -s nullglob
    found=("$HOME"/.ssh/age*)
    if [ ${#found[@]} -eq 0 ]; then
      echo "  (none)"
    else
      for f in "${found[@]}"; do echo "  $f"; done
    fi

    echo ""
    echo "=== Public Keys in keys.nix ==="
    nix eval --raw --impure --expr \
      "(builtins.concatStringsSep \"\n\" (import ./modules/private/_secrets/keys.nix))" 2>/dev/null \
      | sed 's/^/  /' || echo "  (failed to evaluate keys.nix)"

    echo ""
    echo "=== Age Secret Files ==="
    find "$SECRETS_DIR" -name "*.age" 2>/dev/null | sort | sed 's|^modules/private/_secrets/||' | while read -r f; do
      echo "  $f"
    done

    echo ""
    echo "=== Decryption Test ==="
    echo "  (hardware-bound keys require Touch ID / Bitwarden unlock)"
    for identity in "${CONFIGURED[@]}"; do
      [ -f "$identity" ] || continue
      echo "  Identity: $identity"
      find "$SECRETS_DIR" -name "*.age" | sort | while read -r f; do
        name=$(basename "$f")
        if age --decrypt -i "$identity" "$f" > /dev/null 2>&1; then
          echo "    ✓ $name"
        else
          echo "    ✗ $name"
        fi
      done
    done

    echo ""
    echo "=== Deployed Secrets ==="
    declare -A deployed=(
      ["rbw_age_key"]="$HOME/.local/share/rbw_age_key"
    )
    for name in "${!deployed[@]}"; do
      path="${deployed[$name]}"
      if [ -f "$path" ]; then
        info=$(ls -la "$path" | awk '{print $1, $5, "bytes"}')
        echo "  ✓ $name → $path ($info)"
      elif [ -L "$path" ]; then
        target=$(readlink "$path")
        echo "  ⚠ $name → $path (broken symlink → $target)"
        echo "    run 'home-manager switch' to re-decrypt"
      else
        echo "  ✗ $name → $path (MISSING)"
      fi
    done



# Pin mypkgs.copilot-cli to the latest GitHub release (or `just copilot-bump 1.0.123`), then switch.
copilot-bump version="":
    ./mypkgs/update-copilot-cli.sh {{version}}
