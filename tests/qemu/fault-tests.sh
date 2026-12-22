#!/bin/sh
# Fault and anomaly tests for the TS-210 image (QEMU). Runs inside the build container:
#   build/build.sh faults
# Needs the cached QNAP-like disks from a normal test run (tests/qemu/run-tests.sh).
# Every case checks: the system comes up with SSH (rescue always possible), data is served when it
# still exists, and NOT A SINGLE BYTE is written to any attached disk.
set -u
W=${QEMU_WORK:-/work/qemu-faults}; BD=/work/qemu-base; IMG=/work/output-next/images; K=/work/images
mkdir -p $W; cd $W; rm -f -- *.log case-*.out
PASS=0; FAIL=0; T0=$(date +%s)
ok()   { PASS=$((PASS+1)); echo "PASS: $*"; }
bad()  { FAIL=$((FAIL+1)); echo "FAIL: $*"; }
check(){ d=$1; shift; if "$@" >/dev/null 2>&1; then ok "$d"; else bad "$d"; fi; }

B1=$(ls -t $BD/base-*.d1 2>/dev/null | head -1)   # newest cache = current setup
[ -n "$B1" ] || { echo "no cached disks in $BD: run the normal tests first"; exit 2; }
B2=${B1%.d1}.d2; MAN=$W/movie.manifest
grep ' ./Movie/' ${B1%.d1}.manifest | sed 's# ./Movie/# ./#' > $MAN
# Test-only SSH key (never a real one): generated once in the build volume and added
# to the guest by an extra initramfs segment.
mkdir -p /work/testkey
[ -f /work/testkey/id_ed25519 ] || ssh-keygen -q -t ed25519 -N "" -C ts210-tests -f /work/testkey/id_ed25519
cp /work/testkey/id_ed25519 /tmp/key; chmod 600 /tmp/key
mkdir -p /tmp/ta/root/.ssh; cp /work/testkey/id_ed25519.pub /tmp/ta/root/.ssh/authorized_keys
chmod 700 /tmp/ta/root /tmp/ta/root/.ssh; chmod 600 /tmp/ta/root/.ssh/authorized_keys
. /src/tests/qemu/test-profile.sh
( cd /tmp/ta && find . | cpio -o -H newc -R 0:0 --quiet ) > $W/test-auth.cpio
HOSTKEY=$(cat /work/testkey/host_key.pub)
# Boot exactly what U-Boot would hand over: the xz-compressed initramfs, plus the QEMU kernel's
# modules as a second segment (same version, built from the same config as the NAS kernel).
cat $IMG/rootfs.cpio.xz $K/qemu-modules.cpio.xz $W/test-auth.cpio > test-initrd.cpio.xz

# Geometry of partition 3 (data) on the test disks, in 512-byte sectors.
P3S=$(sfdisk -d "$B1" | awk -F'[=,]' '/p3 :/ {gsub(/ /,"",$2); print $2}')
P3N=$(sfdisk -d "$B1" | awk -F'[=,]' '/p3 :/ {gsub(/ /,"",$4); print $4}')
[ -n "$P3S" ] && [ -n "$P3N" ] || { echo "cannot read partition 3 geometry"; sfdisk -d "$B1"; exit 2; }

sshc() { echo "ssh -p $1 -i /tmp/key -o UserKnownHostsFile=/tmp/kh-$1 -o StrictHostKeyChecking=yes -o BatchMode=yes -o ConnectTimeout=5 -o ServerAliveInterval=2 -o ServerAliveCountMax=3 -o ControlMaster=auto -o ControlPath=/tmp/cm-$1 -o ControlPersist=120 root@127.0.0.1"; }
ssh_to() { _sc=$(sshc "$1"); shift; $_sc "$@"; }   # own var name: callers use $c
wait_ssh() { i=0; while [ $i -lt 120 ]; do ssh_to $1 true 2>/dev/null && return 0; sleep 3; i=$((i+1)); done; return 1; }
mon() { python3 - "$W/$1.mon" "$2" <<'PY'
import socket, sys, time
s = socket.socket(socket.AF_UNIX); s.connect(sys.argv[1]); time.sleep(0.3); s.recv(65536)
s.sendall((sys.argv[2] + "\n").encode()); time.sleep(1); print(s.recv(65536).decode(errors="replace"))
PY
}
# drv FILE ID [BLKDEBUG_CONF]
drv() {
  f=$1; [ -n "${3:-}" ] && f="blkdebug:$3:$1"
  echo "-drive file=$f,if=none,format=raw,id=$2 -device scsi-hd,drive=$2,bus=scsi0.0,id=dev-$2"
}
# boot NAME PORT INITRD DRIVE_ARGS...
boot() {
  name=$1 port=$2 initrd=$3; shift 3
  echo "[127.0.0.1]:$port $HOSTKEY" > /tmp/kh-$port
  QEMU_AUDIO_DRV=none qemu-system-arm -M versatilepb -cpu arm926 -m 256 -nographic -no-reboot \
    -kernel $K/qemu-zImage -dtb $K/qemu-versatile-pb.dtb -initrd "$initrd" -append "console=ttyAMA0" \
    -device virtio-scsi-pci,id=scsi0 "$@" \
    -monitor unix:$W/$name.mon,server,nowait \
    -netdev user,id=n0,net=192.168.77.0/24,host=192.168.77.1,dhcpstart=192.168.77.100,hostfwd=tcp:127.0.0.1:$port-192.168.77.2:22,hostfwd=tcp:127.0.0.1:$((port+6508))-192.168.77.2:873 \
    -device virtio-net-pci,netdev=n0,romfile= > $W/$name.log 2>&1 &
  echo $! > $W/$name.pid
}
stop() { # NAME PORT
  pid=$(cat $W/$1.pid); ssh_to $2 sync >/dev/null 2>&1 || true
  kill $pid 2>/dev/null || true; wait $pid 2>/dev/null || true
  ssh -O exit -o ControlPath=/tmp/cm-$2 x 2>/dev/null || true
}
fresh() { cp --sparse=always "$B1" "$1-1.img"; cp --sparse=always "$B2" "$1-2.img"; }
snap()  { for f in "$@"; do cp --sparse=always "$f" "$f.ref"; done; }
unchanged() { # CASE FILES...: every disk must be bit-for-bit identical to its snapshot
  c=$1; shift
  for f in "$@"; do
    if cmp -s "$f.ref" "$f"; then ok "$c: $f unchanged"
    else bad "$c: $f CHANGED"
      cmp -l "$f.ref" "$f" | awk '{b=int(($1-1)/512); if (NR==1 || b!=last+1) {if (NR>1) print "    changed sectors " start "-" last; start=b} last=b} END{if (NR) print "    changed sectors " start "-" last}' | head -10
    fi
  done
}
serves_data() { # CASE PORT [EXTRA_FILE]
  c=$1 p=$2; S=$(sshc $p)
  i=0; while [ $i -lt 150 ] && ! $S test -f /run/ts210/storage-done 2>/dev/null; do sleep 2; i=$((i+1)); done
  check "$c: /mnt/data mounted ro" sh -c "$S grep ' /mnt/data ' /proc/mounts | grep -q ' ro,'"
  i=0; while [ $i -lt 60 ] && ! rsync rsync://127.0.0.1:$((p+6508))/ 2>/dev/null | grep -q Movie; do sleep 1; i=$((i+1)); done
  rm -rf "$W/$c.pull"; mkdir -p "$W/$c.pull"
  timeout 300 rsync -a --timeout=60 rsync://127.0.0.1:$((p+6508))/Movie/ "$W/$c.pull/" >/dev/null 2>&1
  check "$c: all files served, checksums match" sh -c "cd '$W/$c.pull' && sha256sum -c --quiet '$MAN'"
  if ! (cd "$W/$c.pull" && sha256sum -c --quiet "$MAN") >/dev/null 2>&1; then
    echo "DIAG $c: mdstat: $($S cat /proc/mdstat 2>&1 | tr '\n' ' ' | cut -c1-300)"
    echo "DIAG $c: mounts: $($S grep /mnt/data /proc/mounts 2>&1)"
    echo "DIAG $c: storage log: $($S "grep -E 'storage|shares' /var/log/messages | tail -6" 2>&1 | tr '\n' '|')"
  fi
  [ -z "${3:-}" ] || check "$c: $3 present (newer disk used)" sh -c "$S test -f /mnt/data/$3"
}
no_data_but_alive() { # CASE PORT
  S=$(sshc $2)
  i=0; while [ $i -lt 150 ] && ! $S test -f /run/ts210/storage-done 2>/dev/null; do sleep 2; i=$((i+1)); done
  check "$1: ssh alive for rescue" $S true
  check "$1: /mnt/data NOT mounted (nothing to serve)" sh -c "! $S grep -q ' /mnt/data ' /proc/mounts"
}

# ---------------------------------------------------------------------------------------------
case_swapped() { c=swapped; p=2230; fresh $c; snap $c-1.img $c-2.img
  boot $c $p test-initrd.cpio.xz $(drv $c-2.img a) $(drv $c-1.img b)
  if wait_ssh $p; then serves_data $c $p; else bad "$c: no ssh"; fi
  stop $c $p; unchanged $c $c-1.img $c-2.img; }

case_stale() { c=stale; p=2231; fresh $c
  ( cd /src/tests/qemu/mutate-overlay && find . | cpio -o -H newc --quiet ) > mutate-extra.cpio
  cat test-initrd.cpio.xz mutate-extra.cpio > mutate-initrd.cpio
  boot $c-mutate $p mutate-initrd.cpio $(drv $c-1.img a)
  ( sleep 600; kill "$(cat $W/$c-mutate.pid)" 2>/dev/null ) & wd=$!
  wait "$(cat $W/$c-mutate.pid)" 2>/dev/null; kill $wd 2>/dev/null
  grep -q MUTATE-DONE $W/$c-mutate.log || { bad "$c: could not make disk 1 newer"; return; }
  snap $c-1.img $c-2.img
  boot $c $p test-initrd.cpio.xz $(drv $c-1.img a) $(drv $c-2.img b)
  if wait_ssh $p; then serves_data $c $p added-while-degraded.txt; else bad "$c: no ssh"; fi
  stop $c $p; unchanged $c $c-1.img $c-2.img; }

case_md_sb_one() { c=md-sb-one; p=2232; fresh $c
  dd if=/dev/zero of=$c-2.img bs=512 seek=$((P3S+P3N-128)) count=128 conv=notrunc 2>/dev/null
  snap $c-1.img $c-2.img
  boot $c $p test-initrd.cpio.xz $(drv $c-1.img a) $(drv $c-2.img b)
  if wait_ssh $p; then serves_data $c $p; else bad "$c: no ssh"; fi
  stop $c $p; unchanged $c $c-1.img $c-2.img; }

case_md_sb_both() { c=md-sb-both; p=2233; fresh $c
  for n in 1 2; do dd if=/dev/zero of=$c-$n.img bs=512 seek=$((P3S+P3N-128)) count=128 conv=notrunc 2>/dev/null; done
  snap $c-1.img $c-2.img
  boot $c $p test-initrd.cpio.xz $(drv $c-1.img a) $(drv $c-2.img b)
  if wait_ssh $p; then no_data_but_alive $c $p; else bad "$c: no ssh"; fi
  stop $c $p; unchanged $c $c-1.img $c-2.img; }

case_ext4_sb() { c=ext4-sb; p=2234; fresh $c
  for n in 1 2; do dd if=/dev/zero of=$c-$n.img bs=512 seek=$((P3S+2)) count=2 conv=notrunc 2>/dev/null; done
  snap $c-1.img $c-2.img
  boot $c $p test-initrd.cpio.xz $(drv $c-1.img a) $(drv $c-2.img b)
  if wait_ssh $p; then no_data_but_alive $c $p; else bad "$c: no ssh"; fi
  stop $c $p; unchanged $c $c-1.img $c-2.img; }

case_extra_disks() { c=extra-disks; p=2235; fresh $c
  : > $c-blank.img; truncate -s 64M $c-blank.img
  head -c 67108864 /dev/urandom > $c-junk.img
  snap $c-1.img $c-2.img $c-blank.img $c-junk.img
  boot $c $p test-initrd.cpio.xz $(drv $c-junk.img j) $(drv $c-1.img a) $(drv $c-blank.img z) $(drv $c-2.img b)
  if wait_ssh $p; then serves_data $c $p; else bad "$c: no ssh"; fi
  stop $c $p; unchanged $c $c-1.img $c-2.img $c-blank.img $c-junk.img; }

case_dead_disk() { c=dead-disk; p=2236; fresh $c
  printf '[inject-error]\nevent = "read_aio"\nerrno = "5"\n' > $c.blkdebug
  snap $c-1.img $c-2.img
  boot $c $p test-initrd.cpio.xz $(drv $c-1.img a $W/$c.blkdebug) $(drv $c-2.img b)
  if wait_ssh $p; then serves_data $c $p; else bad "$c: no ssh"; fi
  stop $c $p; unchanged $c $c-1.img $c-2.img; }

case_bad_sectors() { c=bad-sectors; p=2237; fresh $c
  : > $c.blkdebug; s=$P3S
  while [ $s -lt $((P3S+P3N)) ]; do
    printf '[inject-error]\nevent = "read_aio"\nerrno = "5"\nsector = "%s"\n\n' $s >> $c.blkdebug
    s=$((s+4093))
  done
  snap $c-1.img $c-2.img
  boot $c $p test-initrd.cpio.xz $(drv $c-1.img a $W/$c.blkdebug) $(drv $c-2.img b)
  if wait_ssh $p; then serves_data $c $p; else bad "$c: no ssh"; fi
  stop $c $p; unchanged $c $c-1.img $c-2.img; }

case_hot_remove() { c=hot-remove; p=2238; fresh $c; snap $c-1.img $c-2.img
  boot $c $p test-initrd.cpio.xz $(drv $c-1.img a) $(drv $c-2.img b)
  if wait_ssh $p; then
    rm -rf "$W/$c.pull"; mkdir -p "$W/$c.pull"
    timeout 300 rsync -a --timeout=60 --bwlimit=2000 rsync://127.0.0.1:$((p+6508))/Movie/ "$W/$c.pull/" >/dev/null 2>&1 & r=$!
    sleep 5; mon $c "device_del dev-a" >/dev/null
    wait $r
    check "$c: transfer finished after disk 1 vanished, checksums match" sh -c "cd '$W/$c.pull' && sha256sum -c --quiet '$MAN'"
    check "$c: ssh still alive" ssh_to $p true
  else bad "$c: no ssh"; fi
  stop $c $p; unchanged $c $c-1.img $c-2.img; }

case_power_cut() { c=power-cut; p=2239; fresh $c; snap $c-1.img $c-2.img
  boot $c-cut $p test-initrd.cpio.xz $(drv $c-1.img a) $(drv $c-2.img b)
  sleep 75; kill -9 "$(cat $W/$c-cut.pid)" 2>/dev/null; wait "$(cat $W/$c-cut.pid)" 2>/dev/null
  boot $c $p test-initrd.cpio.xz $(drv $c-1.img a) $(drv $c-2.img b)
  if wait_ssh $p; then serves_data $c $p; else bad "$c: no ssh"; fi
  stop $c $p; unchanged $c $c-1.img $c-2.img; }

case_slow_disk() { c=slow-disk; p=2240; fresh $c; snap $c-1.img $c-2.img
  # Disk 1 answers every read only after 10 s (a dying disk retrying), served through nbdkit.
  rm -f $W/$c.sock
  nbdkit -f -U $W/$c.sock --filter=delay file $W/$c-1.img rdelay=10 >/dev/null 2>&1 &
  nb=$!
  i=0; while [ $i -lt 50 ] && ! python3 -c "import socket,sys;s=socket.socket(socket.AF_UNIX);s.connect(sys.argv[1])" $W/$c.sock 2>/dev/null; do sleep 0.2; i=$((i+1)); done
  t0=$(date +%s)
  boot $c $p test-initrd.cpio.xz -drive file=nbd+unix:///?socket=$W/$c.sock,if=none,format=raw,id=a -device scsi-hd,drive=a,bus=scsi0.0 $(drv $c-2.img b)
  i=0; while [ $i -lt 300 ] && ! ssh_to $p true 2>/dev/null; do sleep 3; i=$((i+1)); done
  if ssh_to $p true 2>/dev/null; then
    dt=$(( $(date +%s) - t0 ))
    echo "INFO: $c: ssh up after ${dt}s with disk 1 answering every read after 10 s"
    if [ $dt -lt 900 ]; then ok "$c: box reachable despite a dying disk (${dt}s)"; else bad "$c: ssh only after ${dt}s"; fi
    # With 10 s per read, assembling and mounting take very long; on real hardware libata would
    # fail such a disk after its timeouts and the mirror would go on with the healthy one.
    # Required here: reachable box, nothing written. Data availability is reported only.
    S=$(sshc $p); sleep 120
    if $S grep -q " /mnt/data " /proc/mounts 2>/dev/null; then echo "INFO: $c: data mounted within ~4 min"
    else echo "INFO: $c: data not mounted yet after ~4 min (storage still waiting on the slow disk)"; fi
  else bad "$c: no ssh"; fi
  stop $c $p; kill $nb 2>/dev/null; wait $nb 2>/dev/null
  unchanged $c $c-1.img $c-2.img; }

CASES=${FAULT_CASES:-"slow_disk swapped stale md_sb_one md_sb_both ext4_sb extra_disks dead_disk bad_sectors hot_remove power_cut"}
PAR=${FAULT_PAR:-3}
# PAR cases at a time, the next one starts as soon as any ends; output is printed in order at the end.
rm -f $W/case-*.out $W/case-*.done; n=0
for cs in $CASES; do
  while [ $((n - $(ls $W | grep -c '^case-.*\.done$'))) -ge $PAR ]; do sleep 1; done
  ( ( case_$cs ) > $W/case-$cs.out 2>&1; : > $W/case-$cs.done ) & n=$((n+1))
done; wait
for cs in $CASES; do echo "--- $cs"; cat $W/case-$cs.out; done
PASS=$(cat $W/case-*.out | grep -c '^PASS:'); FAIL=$(cat $W/case-*.out | grep -c '^FAIL:')
echo "RESULT: $PASS passed, $FAIL failed (faults, $(( $(date +%s) - T0 ))s)"
[ $FAIL -eq 0 ]
