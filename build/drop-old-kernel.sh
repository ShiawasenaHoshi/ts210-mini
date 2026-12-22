#!/bin/sh
# After a kernel version bump: remove the previous version's trees and modules from the build volume.
# Buildroot leaves them behind, and then the old modules land in the image and qemu-kernel.sh or
# post-image.sh may pick the wrong tree. Runs inside the build container; safe to run every time.
set -eu
OUT=/work/output-next
want=$(sed -n 's/^BR2_LINUX_KERNEL_CUSTOM_VERSION_VALUE="\(.*\)"$/\1/p' /src/build/br2-external/configs/ts210_defconfig)
[ -n "$want" ] || { echo "no kernel version in ts210_defconfig" >&2; exit 1; }
for p in $OUT/build/linux-[0-9]* $OUT/build/linux-headers-[0-9]* \
         $OUT/target/lib/modules/[0-9]* $OUT/per-package/*/target/lib/modules/[0-9]*; do
  [ -d "$p" ] || continue
  v=${p##*/}; v=${v#linux-}; v=${v#headers-}
  [ "$v" = "$want" ] || { echo "removing old kernel files: $p"; rm -rf "$p"; }
done
