#!/bin/sh
# Collect boot artifacts and check that they fit the stock flash partitions.
set -eu
IMG=$BINARIES_DIR
cd "$IMG"
# U-Boot 1.1.4 passes only ATAGs: the device tree is appended to the zImage (CONFIG_ARM_APPENDED_DTB),
# then wrapped as a legacy uImage loaded/started at 0x8000.
cat zImage kirkwood-ts219-6281.dtb > zImage.dtb
# Load/entry 0x01400000: above the stock initrd (0xa00000..0x1300000), so the zImage decompresses
# the kernel to 0x8000 without relocating itself over the initramfs (stock bootcmd layout).
KEND=$(awk '$3=="_end"{print $1}' "$BUILD_DIR"/linux-[0-9]*/System.map | head -1)
[ -n "$KEND" ] && [ $((0x$KEND)) -lt $((0xc0a00000)) ] || { echo "ERROR: kernel _end 0x$KEND reaches the initrd at 0xa00000" >&2; exit 1; }
"$HOST_DIR/bin/mkimage" -A arm -O linux -T kernel -C none -a 0x01400000 -e 0x01400000 \
  -n "ts210 linux" -d zImage.dtb uImage >/dev/null
# Refuse an image without an appended device tree: U-Boot 1.1.4 passes only ATAGs.
if ! LC_ALL=C grep -q "$(printf '\320\015\376\355')" uImage; then
  echo "ERROR: uImage has no appended device tree" >&2; exit 1
fi
# Recompress the initramfs with a 1 MiB dictionary (Buildroot uses 64 MiB, and the kernel must
# allocate the whole dictionary to unpack it - a quarter of the RAM on this box).
xz -dc rootfs.cpio.xz > rootfs.cpio.tmp
xz -T1 -9 --check=crc32 --lzma2=preset=9,dict=1MiB -c rootfs.cpio.tmp > rootfs.cpio.xz
rm -f rootfs.cpio.tmp
# Flash layout: mtd1 Kernel = 2 MiB, mtd2 RootFS1 = 9 MiB.
KMAX=$((0x200000)); RMAX=$((0x900000))
ksz=$(stat -c %s uImage); rsz=$(stat -c %s rootfs.cpio.xz)
# U-Boot copies a fixed 9 MiB from flash; pad with zeros (skipped by the initramfs unpacker).
rm -f mtd2-rootfs.bin   # a too-big rootfs must not leave the previous build's file here
if [ "$rsz" -le "$RMAX" ]; then
  cp rootfs.cpio.xz mtd2-rootfs.bin
  truncate -s "$RMAX" mtd2-rootfs.bin
fi
{
  echo "uImage          $ksz / $KMAX bytes $( [ "$ksz" -le "$KMAX" ] && echo OK || echo TOO-BIG)"
  echo "rootfs.cpio.xz  $rsz / $RMAX bytes $( [ "$rsz" -le "$RMAX" ] && echo OK || echo TOO-BIG)"
} | tee sizes.txt
# Network boot (U-Boot tftpboot + bootm): ramdisk as a U-Boot image loaded to 0x01100000
# (load address 0 is a known trap on this U-Boot, see docs/hardware.md).
"$HOST_DIR/bin/mkimage" -A arm -O linux -T ramdisk -C none -a 0x01100000 -e 0x01100000 \
  -n "ts210 initramfs" -d rootfs.cpio.xz uInitrd >/dev/null
[ "$ksz" -le "$KMAX" ] && [ "$rsz" -le "$RMAX" ] || { echo "ERROR: image does not fit the flash partitions" >&2; exit 1; }
# The real image as it will boot on the NAS: no setuid files, no SSH keys of any kind, modules indexed.
LIST=$(xz -dc rootfs.cpio.xz | cpio -tv 2>/dev/null)
echo "$LIST" | grep -qE '^-rws' && { echo "ERROR: setuid file in the image" >&2; echo "$LIST" | grep -E '^-rws' >&2; exit 1; }
# A login key here would open every NAS running this image to its owner; a shared host key could be faked.
echo "$LIST" | grep -E ' root/\.ssh/.|_host_key$|id_(rsa|ed25519)' >&2 && { echo "ERROR: SSH key in the image" >&2; exit 1; }
echo "$LIST" | grep -qE 'lib/modules/[^/]+/modules\.dep$' || { echo "ERROR: no modules.dep" >&2; exit 1; }
sha256sum uImage uInitrd rootfs.cpio.xz mtd2-rootfs.bin > SHA256SUMS
