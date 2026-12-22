#!/bin/sh
# QEMU test kernel = the REAL TS-210 kernel config (linux.fragment) + qemu-delta.fragment,
# built from the same source and toolchain as the NAS kernel. Modules are built too and packed
# as an extra initramfs segment, so tests load nfsd/ksmbd/crypto as modules exactly like the NAS.
set -eu
OUT=/work/output-next
SRC=$(ls -d $OUT/build/linux-6.* | grep -v headers | head -1)
# Never run rsync --delete with an empty or unexpected source (once copied the whole container
# into itself, 70+ GB): the kernel tree must exist and look like one.
[ -n "$SRC" ] && [ -f "$SRC/Makefile" ] && [ -d "$SRC/arch/arm" ] || { echo "no extracted kernel tree under $OUT/build: run 'make image' first" >&2; exit 1; }
CC=$(ls $OUT/host/bin/arm-buildroot-linux-*-gcc | head -1); CROSS=${CC%gcc}
KO=/work/qemu-kernel; MODS=/work/qemu-modules
mkdir -p $KO
# Buildroot builds in-tree; use a clean copy so O= builds are allowed.
rsync -a --delete "$SRC"/ /work/qemu-src/
make -s -C /work/qemu-src ARCH=arm mrproper
SRC=/work/qemu-src
cat /src/build/br2-external/board/ts210/linux.fragment /src/build/qemu-delta.fragment > /tmp/qemu.fragment
make -s -C "$SRC" O=$KO ARCH=arm CROSS_COMPILE="$CROSS" KCONFIG_ALLCONFIG=/tmp/qemu.fragment allnoconfig
for o in $(grep -oE '^CONFIG_[A-Z0-9_]+=[ym]' /tmp/qemu.fragment); do
  grep -qx "$o" $KO/.config || echo "WARNING: $o not set in the QEMU kernel"
done
make -s -C "$SRC" O=$KO ARCH=arm CROSS_COMPILE="$CROSS" -j"$(nproc)" zImage modules arm/versatile-pb.dtb 2>/dev/null \
  || make -s -C "$SRC" O=$KO ARCH=arm CROSS_COMPILE="$CROSS" -j"$(nproc)" zImage modules versatile-pb.dtb
rm -rf $MODS; mkdir -p $MODS
make -s -C "$SRC" O=$KO ARCH=arm CROSS_COMPILE="$CROSS" INSTALL_MOD_PATH=$MODS INSTALL_MOD_STRIP=1 modules_install
rm -f $MODS/lib/modules/*/build $MODS/lib/modules/*/source
mkdir -p /work/images
( cd $MODS && find . | cpio -o -H newc --quiet ) | xz -T1 --check=crc32 --lzma2=dict=1MiB > /work/images/qemu-modules.cpio.xz
cp $KO/arch/arm/boot/zImage /work/images/qemu-zImage
cp $(find $KO/arch/arm/boot/dts -name versatile-pb.dtb | head -1) /work/images/qemu-versatile-pb.dtb
echo "qemu kernel: $(stat -c %s /work/images/qemu-zImage) bytes, modules: $(ls $MODS/lib/modules/*/kernel -R | grep -c '\.ko')"
