#!/bin/sh
# Performance tests with QEMU throttled towards the real TS-210 (run LAST, after functional and
# security tests are green).
#   make perf                 calibrate CPU speed, then measure
# Calibration: on the real NAS (QTS, 2026-12-18) `dd if=/dev/zero bs=1M count=64 | md5sum` takes
# 4-5 s and `... count=32 | gzip -1` 3 s. We pick the -icount shift whose guest timing is closest.
# Disks are throttled to a 7200 rpm HDD (~150 MB/s, ~120 IOPS). Network is not throttled: on this
# box the CPU, not the gigabit link, is the limit.
set -u
W=/work/qemu-perf; BD=/work/qemu-base; IMG=/work/output-next/images; K=/work/images
mkdir -p $W; cd $W; rm -f -- *.log
B1=$(ls -t $BD/base-*.d1 | head -1); B2=${B1%.d1}.d2
mkdir -p /work/testkey
[ -f /work/testkey/id_ed25519 ] || ssh-keygen -q -t ed25519 -N "" -C ts210-tests -f /work/testkey/id_ed25519
cp /work/testkey/id_ed25519 /tmp/key; chmod 600 /tmp/key
mkdir -p /tmp/ta/root/.ssh; cp /work/testkey/id_ed25519.pub /tmp/ta/root/.ssh/authorized_keys
chmod 700 /tmp/ta/root /tmp/ta/root/.ssh; chmod 600 /tmp/ta/root/.ssh/authorized_keys
. /src/tests/qemu/test-profile.sh
( cd /tmp/ta && find . | cpio -o -H newc -R 0:0 --quiet ) > test-auth.cpio
cat $IMG/rootfs.cpio.xz $K/qemu-modules.cpio.xz test-auth.cpio > initrd.cpio.xz
HOSTKEY=$(cat /work/testkey/host_key.pub)
P=2290
S="ssh -p $P -i /tmp/key -o UserKnownHostsFile=/tmp/kh -o StrictHostKeyChecking=yes -o BatchMode=yes -o ConnectTimeout=5 -o ServerAliveInterval=2 -o ServerAliveCountMax=3 root@127.0.0.1"
echo "[127.0.0.1]:$P $HOSTKEY" > /tmp/kh
THR="throttling.bps-total=150000000,throttling.iops-total=120"

boot() { # ICOUNT_SHIFT (empty = no icount)
  cp --sparse=always "$B1" d1.img; cp --sparse=always "$B2" d2.img
  ic=; [ -n "$1" ] && ic="-icount shift=$1,align=off,sleep=on"
  QEMU_AUDIO_DRV=none qemu-system-arm -M versatilepb -cpu arm926 -m 256 -nographic -no-reboot $ic \
    -kernel $K/qemu-zImage -dtb $K/qemu-versatile-pb.dtb -initrd initrd.cpio.xz -append "console=ttyAMA0" \
    -device ich9-ahci,id=ahci \
    -drive file=d1.img,if=none,format=raw,id=a,$THR -device ide-hd,drive=a,bus=ahci.0 \
    -drive file=d2.img,if=none,format=raw,id=b,$THR -device ide-hd,drive=b,bus=ahci.1 \
    -device virtio-rng-pci -serial mon:stdio -serial null -rtc base=2026-12-18T12:00:00 \
    -netdev user,id=n0,net=192.168.77.0/24,host=192.168.77.1,hostfwd=tcp:127.0.0.1:$P-192.168.77.2:22,hostfwd=tcp:127.0.0.1:$((P+6508))-192.168.77.2:873,hostfwd=tcp:127.0.0.1:$((P+8000))-192.168.77.2:445,hostfwd=tcp:127.0.0.1:$((P+9000))-192.168.77.2:2049 \
    -device virtio-net-pci,netdev=n0,romfile= > boot-$1.log 2>&1 &
  Q=$!; T0=$(date +%s)
  i=0; while [ $i -lt 300 ] && ! $S true 2>/dev/null; do sleep 2; i=$((i+1)); done
  BOOT=$(( $(date +%s) - T0 ))
}
stop() { kill $Q 2>/dev/null; wait $Q 2>/dev/null; }
md5time() { $S 's=$(date +%s); dd if=/dev/zero bs=1048576 count=64 2>/dev/null | md5sum >/dev/null; echo $(( $(date +%s) - s ))'; }

# --- 1. calibrate ---
best=""; bestd=999
for sh in 0 1 2 3; do
  boot $sh
  t=$(md5time); stop
  d=$(( t > 4 ? t - 4 : 4 - t ))
  echo "CAL: icount shift=$sh: md5 64MB in ${t}s (NAS: 4-5s), boot to ssh ${BOOT}s"
  [ $d -lt $bestd ] && { bestd=$d; best=$sh; }
done
echo "CAL: using icount shift=$best"

# --- 2. measure at the calibrated speed ---
boot $best
echo "PERF: boot to ssh: ${BOOT}s (calibrated CPU, throttled disks)"
i=0; while [ $i -lt 120 ] && ! $S test -f /run/ts210/storage-done 2>/dev/null; do sleep 2; i=$((i+1)); done
echo "PERF: disks assembled and mounted: $(( $(date +%s) - T0 ))s after power-on"
i=0; while [ $i -lt 60 ] && ! rsync rsync://127.0.0.1:$((P+6508))/ 2>/dev/null | grep -q Movie; do sleep 2; i=$((i+1)); done
rate() { # NAME BYTES SECONDS [FILE]  - FILE: what actually arrived (a timeout must not look like success)
  if [ -n "${4:-}" ] && [ "$(stat -c %s "$4" 2>/dev/null || echo 0)" -ne "$2" ]; then
    echo "PERF: $1: FAILED (got $(stat -c %s "$4" 2>/dev/null || echo 0) of $2 bytes in $3 s)"; return; fi
  [ "$3" -gt 0 ] && echo "PERF: $1: $(( $2 / $3 / 1024 )) KB/s ($2 bytes in $3 s)" || echo "PERF: $1: $2 bytes in <1 s"
}
SZ=25165824   # Movie/film.mkv in the test data: 24 MiB
rm -rf pull; mkdir pull
s=$(date +%s); timeout 600 rsync -a rsync://127.0.0.1:$((P+6508))/Movie/film.mkv pull/ 2>/dev/null; rate "rsync read" $SZ $(( $(date +%s) - s )) pull/film.mkv
s=$(date +%s); timeout 600 smbclient -N -p $((P+8000)) //127.0.0.1/Movie -c 'get film.mkv /tmp/f.smb' >/dev/null 2>&1; rate "smb read" $SZ $(( $(date +%s) - s )) /tmp/f.smb
mkdir -p /mnt/nfsp; umount -f -l /mnt/nfsp 2>/dev/null; rm -f /tmp/f.smb /tmp/f.nfs
if mount -t nfs4 -o port=$((P+9000)),proto=tcp,ro 127.0.0.1:/ /mnt/nfsp 2>/dev/null; then
  s=$(date +%s); timeout 600 cat /mnt/nfsp/Movie/film.mkv > /tmp/f.nfs; rate "nfs read" $SZ $(( $(date +%s) - s )) /tmp/f.nfs; umount -f -l /mnt/nfsp
else echo "PERF: nfs read: mount failed"; fi
# Memory under load: three readers at once.
# Wait only for these readers: a bare `wait` would also wait for QEMU, which never exits.
rm -rf pull2
timeout 600 rsync -a rsync://127.0.0.1:$((P+6508))/Movie/ pull2/ >/dev/null 2>&1 & R1=$!
timeout 600 smbclient -N -p $((P+8000)) //127.0.0.1/Movie -c 'get film.mkv /tmp/f2' >/dev/null 2>&1 & R2=$!
sleep 3
echo "PERF: memory during parallel rsync+smb: $($S free | awk '/Mem/{print $3" kB used, "$4" kB free"}')"
wait $R1 $R2
echo "PERF: load average: $($S cat /proc/loadavg)"
stop
echo "PERF: done"
