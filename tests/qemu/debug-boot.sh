#!/bin/sh
# Boot the current image on the cached test disks and run diagnostic commands over SSH.
#   make debug CMD='tail -50 /var/log/messages; ps'
set -u
W=/work/qemu-debug; BD=/work/qemu-base; IMG=/work/output-next/images; K=/work/images
mkdir -p $W; cd $W
B1=$(ls -t $BD/base-*.d1 | head -1); B2=${B1%.d1}.d2
cp --sparse=always "$B1" d1.img; cp --sparse=always "$B2" d2.img
# Test-only SSH key (never a real one): generated once in the build volume and added
# to the guest by an extra initramfs segment.
mkdir -p /work/testkey
[ -f /work/testkey/id_ed25519 ] || ssh-keygen -q -t ed25519 -N "" -C ts210-tests -f /work/testkey/id_ed25519
cp /work/testkey/id_ed25519 /tmp/key; chmod 600 /tmp/key
mkdir -p /tmp/ta/root/.ssh; cp /work/testkey/id_ed25519.pub /tmp/ta/root/.ssh/authorized_keys
chmod 700 /tmp/ta/root /tmp/ta/root/.ssh; chmod 600 /tmp/ta/root/.ssh/authorized_keys
. /src/tests/qemu/test-profile.sh
( cd /tmp/ta && find . | cpio -o -H newc -R 0:0 --quiet ) > $W/test-auth.cpio
cat $IMG/rootfs.cpio.xz $K/qemu-modules.cpio.xz $W/test-auth.cpio > rootfs.cpio
echo "[127.0.0.1]:2299 $(cat /work/testkey/host_key.pub)" > /tmp/kh
QEMU_AUDIO_DRV=none qemu-system-arm -M versatilepb -cpu arm926 -m 256 -nographic -no-reboot \
  -kernel $K/qemu-zImage -dtb $K/qemu-versatile-pb.dtb -initrd rootfs.cpio -append "console=ttyAMA0" \
  -device virtio-scsi-pci,id=scsi0 \
  -drive file=d1.img,if=none,format=raw,id=a -device scsi-hd,drive=a,bus=scsi0.0 \
  -drive file=d2.img,if=none,format=raw,id=b -device scsi-hd,drive=b,bus=scsi0.0 \
  -device virtio-rng-pci -serial mon:stdio -serial null \
  -netdev user,id=n0,net=192.168.77.0/24,host=192.168.77.1,hostfwd=tcp:127.0.0.1:2299-192.168.77.2:22,hostfwd=tcp:127.0.0.1:8799-192.168.77.2:873,hostfwd=tcp:127.0.0.1:11299-192.168.77.2:2049 \
  -device virtio-net-pci,netdev=n0,romfile= > console.log 2>&1 &
Q=$!
S="ssh -p 2299 -i /tmp/key -o UserKnownHostsFile=/tmp/kh -o BatchMode=yes -o ConnectTimeout=5 root@127.0.0.1"
i=0; while [ $i -lt 100 ] && ! $S true 2>/dev/null; do sleep 3; i=$((i+1)); done
sleep ${SETTLE:-20}
$S "$CMD"
echo "=== host side"; sh -c "${HOSTCMD:-true}"
kill $Q
