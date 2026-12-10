#!/usr/bin/env bash
set -euo pipefail

# Adds a WSL kernel release to the flake: fetches its x86_64 config into
# conf/, its arm64 config into conf/arm64/ and its source hash into
# `kernels` in flake.nix.
#
#   ./add-kernel.sh                  # the newest linux-msft-wsl-* tag
#   ./add-kernel.sh 6.18.54.1
#   ./add-kernel.sh "$(uname -r)"    # the kernel this WSL runs
#
# Run inside WSL on that kernel, it takes /proc/config.gz for that arch.
# Otherwise it takes the in-tree config, which is not olddefconfig'd (stale header, different
# order; the flake's config check compares values only) and can lack modules
# the shipped kernel has (6.18.58.1: CRYPTO_CAMELLIA, CRYPTO_KRB5*).

cd "$(dirname "$0")"
repo=microsoft/WSL2-Linux-Kernel

version="${1:-}"
version="${version%%-*}"
if [ -z "${version}" ]; then
  version="$(git ls-remote --tags --refs "https://github.com/${repo}" 'linux-msft-wsl-*' \
    | sed 's|.*/linux-msft-wsl-||' | sort -V | tail -n1)"
fi
tag="linux-msft-wsl-${version}"

config="$(mktemp)"
arm64_config="$(mktemp)"
trap 'rm -f "${config}" "${arm64_config}"' EXIT

# fetch_config <uname -m> <path in the tree> <output>
fetch_config() {
  if [ "$(uname -r | cut -d- -f1)" = "${version}" ] && [ "$(uname -m)" = "$1" ] && [ -r /proc/config.gz ]; then
    zcat /proc/config.gz > "$3"
  else
    curl -fsSL -o "$3" "https://raw.githubusercontent.com/${repo}/${tag}/$2"
  fi
}
fetch_config x86_64 arch/x86/configs/config-wsl "${config}"
fetch_config aarch64 arch/arm64/configs/config-wsl-arm64 "${arm64_config}"

localversion="$(sed -n 's/^CONFIG_LOCALVERSION="\(.*\)"$/\1/p' "${config}")"
release="${version}${localversion}"
conf="conf/kernel-${release}.conf"

if grep -qF "\"${release}\" = " flake.nix; then
  echo "add-kernel.sh: ${release} is already in flake.nix" >&2
  exit 1
fi

echo "add-kernel.sh: prefetching ${tag} (a few hundred MB)"
hash="$(nix flake prefetch --json "github:${repo}/${tag}" | jq -r .hash)"

cp "${config}" "${conf}"
mkdir -p conf/arm64
cp "${arm64_config}" "conf/arm64/kernel-${release}.conf"
# The entries are sorted by version; a new release goes last.
sed -i "/^      kernels = {/,/^      };/ s|^      };|        \"${release}\" = \"${hash}\";\n      };|" flake.nix

echo "add-kernel.sh: added ${release} (${conf}, conf/arm64/kernel-${release}.conf, ${hash})"
echo "build it with: nix build '.#\"wsl-kernel-dev-${release}\"' (arm64: wsl-kernel-dev-arm64-${release})"
echo "git add conf before building, the flake only sees tracked files"
