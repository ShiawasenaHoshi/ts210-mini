#!/bin/sh
# Regenerate a full kernel config from allnoconfig + fragment. Runs inside the build container.
# Usage: gen-kconfig.sh <kernel-src> <fragment> <out-config> [arm-defconfig-target]
set -eu
src=$1 frag=$2 out=$3
tmp=$(mktemp -d)
make -s -C "$src" O="$tmp" ARCH=arm CROSS_COMPILE=arm-linux-gnueabi- KCONFIG_ALLCONFIG="$frag" allnoconfig
cp "$tmp/.config" "$out"
# Report fragment options that did not survive (missing deps or renamed symbols).
grep -E '^CONFIG_[A-Z0-9_]+=' "$frag" | while IFS= read -r line; do
  grep -qxF "$line" "$out" || echo "MISSING: $line"
done
rm -rf "$tmp"
