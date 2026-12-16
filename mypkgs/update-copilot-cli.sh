#!/usr/bin/env bash
# Pin mypkgs.copilot-cli to the latest (or given) GitHub release: writes copilot-cli.json.
set -euo pipefail
cd "$(dirname "$0")"
v=${1:-$(curl -fsSL https://api.github.com/repos/github/copilot-cli/releases/latest | jq -r .tag_name)}
v=${v#v}
sums=$(curl -fsSL "https://github.com/github/copilot-cli/releases/download/v$v/SHA256SUMS.txt")
sri() { local hex; hex=$(awk -v f="github-copilot-$v-$1.tgz" '$2==f{print $1}' <<<"$sums")
        [ -n "$hex" ] || { echo "no checksum for $1" >&2; exit 1; }
        echo "sha256-$(xxd -r -p <<<"$hex" | base64)"; }
jq -n --arg v "$v" --arg da "$(sri darwin-arm64)" --arg dx "$(sri darwin-x64)" --arg lx "$(sri linux-x64)" --arg la "$(sri linux-arm64)" \
  '{version:$v, hashes:{"aarch64-darwin":$da, "x86_64-darwin":$dx, "x86_64-linux":$lx, "aarch64-linux":$la}}' > copilot-cli.json
echo "copilot-cli pinned to $v"
