#!/bin/sh
# Rehearsal of ts210-split (mirror -> two volumes) on copies of the QNAP-like test disks.
#   build/build.sh split        (make split-test)
# Needs the cached disks from a normal test run (tests/qemu/run-tests.sh).
# Cases:
#   clean      dry run changes no byte; split; data intact, md0 = 1 clean device, data2 empty;
#              file services back; reboot keeps it; running again says "already done".
#   cut1..cut5 hard power cut right after step N; the next boot must serve the old data and must
#              not mount a half-made data2; running the same command again must finish the job.
#   dirty      power cut while the mirror is being written (resync pending, like a real
#              outage): split must still work although arrays are read-only and never resync.
#   busy       an SSH shell sits in /mnt/data: refused before any change, services come back.
#   keepbad    the KEEP half is faulty: refused, the other copy is left alone.
#   cut5m      power cut in the middle of mke2fs: no half-made data2 mounted, rerun finishes.
#   args       wrong arguments and a missing SMART self-test are refused before anything is written.
#   mismatch   the two halves differ in one block: md check finds it, refused, nothing changed.
#   fsbad      real file system damage: e2fsck -n finds it, nothing repaired, nothing erased; a
#              rerun stops at the same place.
#   notempty   a used data2 that lost its label: a rerun refuses to format it.
#   rwmode     writes on (DISKS_RO=0): refused before anything else.
# The data array gets a write-intent bitmap first (as on the NAS since 2026-12-20).
set -u
W=${QEMU_WORK:-/work/qemu-split}; BD=/work/qemu-base; IMG=/work/output-next/images; K=/work/images
mkdir -p $W; cd $W; rm -f -- *.log case-*.out
T0=$(date +%s)
B1=$(ls -t $BD/base-*.d1 2>/dev/null | head -1)
[ -n "$B1" ] || { echo "no cached disks in $BD: run the normal tests first"; exit 2; }
B2=${B1%.d1}.d2; cp ${B1%.d1}.manifest $W/full.manifest
grep ' ./Movie/' $W/full.manifest | sed 's# ./Movie/# ./#' > $W/movie.manifest
mkdir -p /work/testkey
[ -f /work/testkey/id_ed25519 ] || ssh-keygen -q -t ed25519 -N "" -C ts210-tests -f /work/testkey/id_ed25519
cp /work/testkey/id_ed25519 /tmp/key; chmod 600 /tmp/key
rm -rf /tmp/ta; mkdir -p /tmp/ta/root/.ssh; cp /work/testkey/id_ed25519.pub /tmp/ta/root/.ssh/authorized_keys
chmod 700 /tmp/ta/root /tmp/ta/root/.ssh; chmod 600 /tmp/ta/root/.ssh/authorized_keys
. /src/tests/qemu/test-profile.sh
( cd /tmp/ta && find . | cpio -o -H newc -R 0:0 --quiet ) > $W/test-auth.cpio
HOSTKEY=$(cat /work/testkey/host_key.pub)
cat $IMG/rootfs.cpio.xz $K/qemu-modules.cpio.xz $W/test-auth.cpio > $W/test-initrd.cpio.xz
rm -rf /tmp/rwx; mkdir -p /tmp/rwx/etc; printf 'DISKS_RO=0\n' > /tmp/rwx/etc/ts210.local
( cd /tmp/rwx && find . | cpio -o -H newc --quiet ) | cat $W/test-initrd.cpio.xz - > $W/rw-initrd.cpio
# p3 START SIZE of a disk image (sectors)
p3() { sfdisk -d "$1" | awk -F'[=,]' '/img3 /{gsub(/ /,""); print $2, $4}'; }

sshc() { echo "ssh -p $1 -i /tmp/key -o UserKnownHostsFile=/tmp/kh-$1 -o StrictHostKeyChecking=yes -o BatchMode=yes -o ConnectTimeout=5 -o ServerAliveInterval=2 -o ServerAliveCountMax=3 -o ControlMaster=auto -o ControlPath=/tmp/cm-$1 -o ControlPersist=120 root@127.0.0.1"; }
boot() { # NAME PORT DISK1 DISK2 (AHCI, like the main tests)
  echo "[127.0.0.1]:$2 $HOSTKEY" > /tmp/kh-$2
  QEMU_AUDIO_DRV=none qemu-system-arm -M versatilepb -cpu arm926 -m 256 -nographic -no-reboot \
    -kernel $K/qemu-zImage -dtb $K/qemu-versatile-pb.dtb -initrd ${INITRD:-$W/test-initrd.cpio.xz} -append "console=ttyAMA0" \
    -device ich9-ahci,id=ahci \
    -drive file=$3,if=none,format=raw,id=d1 -device ide-hd,drive=d1,bus=ahci.0 \
    -drive file=$4,if=none,format=raw,id=d2 -device ide-hd,drive=d2,bus=ahci.1 \
    -device virtio-rng-pci -rtc base=2026-12-19T12:00:00 \
    -netdev user,id=n0,net=192.168.77.0/24,host=192.168.77.1,dhcpstart=192.168.77.100,hostfwd=tcp:127.0.0.1:$2-192.168.77.2:22,hostfwd=tcp:127.0.0.1:$(($2+6508))-192.168.77.2:873 \
    -device virtio-net-pci,netdev=n0,romfile= >> $W/$1.log 2>&1 &
  echo $! > $W/$1.pid
}
down() { # NAME PORT: power cut (QEMU killed), or wait for a guest that already reset itself
  pid=$(cat $W/$1.pid); i=0
  while kill -0 $pid 2>/dev/null && [ $i -lt ${3:-0} ]; do sleep 1; i=$((i+1)); done
  kill $pid 2>/dev/null || true; wait $pid 2>/dev/null || true
  ssh -O exit -o ControlPath=/tmp/cm-$2 x 2>/dev/null || true
}

run_case() { # CASE PORT
  c=$1 p=$2 S=$(sshc $2) pass=0 fail=0
  ok()  { pass=$((pass+1)); echo "PASS: $c: $*"; }
  bad() { fail=$((fail+1)); echo "FAIL: $c: $*"; }
  check() { d=$1; shift; if "$@" >/dev/null 2>&1; then ok "$d"; else bad "$d"; fi; }
  up() { i=0; while [ $i -lt 120 ]; do $S test -f /run/ts210/storage-done 2>/dev/null && return 0; sleep 3; i=$((i+1)); done; return 1; }
  old_data_ok() { $S 'cd /mnt/data && sha256sum -c -s -' < $W/full.manifest; }
  rsync_ok() { rm -rf $W/$c.pull; mkdir $W/$c.pull; i=0
    while [ $i -lt 60 ]; do rsync -a rsync://127.0.0.1:$((p+6508))/Movie/ $W/$c.pull/ 2>/dev/null && break; sleep 2; i=$((i+1)); done
    ( cd $W/$c.pull && sha256sum -c --quiet $W/movie.manifest ); }
  split_done() { # after a finished split: layout, data, services
    M=/dev/$($S ls /sys/class/block/sda3/holders 2>/dev/null)
    check "data array ($M) has 1 device, sda3" sh -c "$S mdadm --detail $M | grep -q 'Raid Devices : 1' && $S mdadm --detail $M | grep -q 'active sync.*/dev/sda3'"
    check "data array clean, not degraded" sh -c "$S mdadm --detail $M | grep -E 'State :' | grep -qv -e degraded -e recover"
    check "sdb3 holds no md superblock" sh -c "! $S mdadm --examine /dev/sdb3"
    check "data2 mounted read-only on /mnt/data2" sh -c "$S grep ' /mnt/data2 ' /proc/mounts | grep -q ' ro,'"
    check "data2 is the new empty volume" sh -c "[ \"\$($S ls -A /mnt/data2)\" = lost+found ]"
    check "data2 top folder belongs to nobody (writers are mapped to nobody)" $S 'ls -lnd /mnt/data2 | awk "{exit !(\$3 == 65534)}"'
    check "no bitmap left on the one-device array" sh -c "! $S mdadm --detail $M | grep -q 'Intent Bitmap'"
    check "every old file intact on /mnt/data" old_data_ok
    check "QTS system arrays (sdX1, sdX4) untouched: same array on both disks, not assembled" $S 'u() { mdadm --examine /dev/$1 2>/dev/null | sed -n "s/^ *Array UUID : //p"; }; [ -n "$(u sda1)" ] && [ "$(u sda1)" = "$(u sdb1)" ] && [ -n "$(u sda4)" ] && [ "$(u sda4)" = "$(u sdb4)" ] && ! grep -qE "sd[a-z][14]\[" /proc/mdstat'
    check "disks read-only again" sh -c "[ \$($S cat /sys/class/block/sdb3/ro) = 1 ] && [ \$($S cat /sys/class/block/sda3/ro) = 1 ]"
    check "no swap left on" sh -c "[ \$($S grep -c '^/' /proc/swaps) -eq 0 ]"
    check "file services back (rsync Movie checksums)" rsync_ok
  }
  cp --sparse=always "$B1" $W/$c-1.img; cp --sparse=always "$B2" $W/$c-2.img
  case $c in
  mismatch) # one block of the WIPE half differs (silent corruption)
    set -- $(p3 $W/$c-2.img); dd if=/dev/urandom of=$W/$c-2.img bs=512 seek=$(($1 + 200000)) count=8 conv=notrunc 2>/dev/null ;;
  fsbad) # real damage on both halves alike (journal replayed first, then a wrong link count)
    set -- $(p3 $W/$c-1.img); dd if=$W/$c-1.img of=$W/$c.p3 bs=512 skip=$1 count=$2 2>/dev/null
    e2fsck -fy $W/$c.p3 >/dev/null 2>&1; debugfs -w -R "set_inode_field /Movie/film.mkv links_count 7" $W/$c.p3 >/dev/null 2>&1
    fsb=$(( $(dumpe2fs -h $W/$c.p3 2>/dev/null | sed -n 's/^Block count: *//p') * 8 ))
    for n in 1 2; do set -- $(p3 $W/$c-$n.img); dd if=$W/$c.p3 of=$W/$c-$n.img bs=512 seek=$1 count=$fsb conv=notrunc 2>/dev/null; done
    rm -f $W/$c.p3 ;;
  esac
  [ $c = rwmode ] && INITRD=$W/rw-initrd.cpio boot $c $p $W/$c-1.img $W/$c-2.img || boot $c $p $W/$c-1.img $W/$c-2.img
  up || { bad "no boot"; tail -30 $W/$c.log; echo "RESULT-CASE $c $pass $fail"; return; }
  # As on the NAS: the data array carries a write-intent bitmap (added when writes were turned on).
  case $c in args|rwmode) ;; *)
    M=/dev/$($S ls /sys/class/block/sda3/holders)
    $S "hdparm -r0 /dev/sda /dev/sda3 /dev/sdb /dev/sdb3 >/dev/null; mdadm --readwrite $M; mdadm --grow --bitmap=internal $M; mdadm --readonly $M; hdparm -r1 /dev/sda /dev/sda3 /dev/sdb /dev/sdb3 >/dev/null" >/dev/null 2>&1
    check "precondition: data array has a write-intent bitmap" sh -c "$S mdadm --detail $M | grep -q 'Intent Bitmap'" ;;
  esac
  case $c in
  args)
    cp --sparse=always $W/$c-1.img $W/$c-1.ref; cp --sparse=always $W/$c-2.img $W/$c-2.ref
    check "same disk twice refused" sh -c "! $S ts210-split --keep sda --wipe sda --yes"
    check "missing disk refused" sh -c "! $S ts210-split --keep sda --wipe sdc --yes"
    check "keep disk not in md0 refused" sh -c "! $S ts210-split --keep sdc --wipe sdb --yes"
    check "partition instead of disk refused" sh -c "! $S ts210-split --keep sda3 --wipe sdb --yes"
    check "without proven SMART health (no table, no self-test) refused" sh -c "$S ts210-split --keep sda --wipe sdb --yes 2>&1 | grep -qE 'extended self-test|not readable'"
    check "dry run (no --yes) prints the plan" sh -c "$S ts210-split --keep sda --wipe sdb --skip-selftest-check | grep -q 'dry run'"
    $S 'cat > /tmp/fsmart; chmod +x /tmp/fsmart' < /src/tests/qemu/guest/fake-smartctl
    check "SMART (real format): fresh extended test passes the checks (dry run)" sh -c "$S 'TS210_SMARTCTL=/tmp/fsmart ts210-split --keep sda --wipe sdb' | grep -q 'dry run'"
    check "SMART (real format): test 100+ hours old refused" sh -c "$S 'FAKE_LIFE=13500 TS210_SMARTCTL=/tmp/fsmart ts210-split --keep sda --wipe sdb' 2>&1 | grep -q 'is old'"
    check "SMART (real format): unreadable attribute table refused" sh -c "$S 'FAKE_EMPTY=1 TS210_SMARTCTL=/tmp/fsmart ts210-split --keep sda --wipe sdb' 2>&1 | grep -q 'not readable'"
    down $c $p
    check "nothing written to disk 1" cmp -s $W/$c-1.ref $W/$c-1.img
    check "nothing written to disk 2" cmp -s $W/$c-2.ref $W/$c-2.img ;;
  clean)
    timeout 900 $S ts210-split --keep sda --wipe sdb --yes --skip-selftest-check > $W/$c.split 2>&1; rc=$?
    check "split exit 0" [ $rc -eq 0 ]
    check "split reports done" grep -q 'done: /dev/md' $W/$c.split
    check "e2fsck ran with swap on the QTS swap mirror" grep -q 'swap on /dev/md' $W/$c.split
    check "mirror compared first: 0 mismatches" grep -q 'mirror check: 0 mismatches' $W/$c.split
    check "bitmap removed before shrinking to one device" grep -q 'removing the write-intent bitmap' $W/$c.split
    split_done
    check "second run: already done" sh -c "$S ts210-split --keep sda --wipe sdb --yes --skip-selftest-check | grep -q 'already done'"
    down $c $p 0; boot $c $p $W/$c-1.img $W/$c-2.img
    if up; then ok "boot after split"; split_done; else bad "no boot after split"; fi
    down $c $p ;;
  dirty)
    M=/dev/$($S ls /sys/class/block/sda3/holders)
    # Rewrite the same bytes over and over (data unchanged), then cut the power mid-write.
    # Unmount the data volume (as ts210-split does), then keep rewriting the same bytes on the
    # mirror (data unchanged) and cut the power while md has it marked dirty.
    D=/sys/block/${M#/dev/}/md
    $S "rm -f /run/ts210/data-ready; killall rsync ksmbd.mountd rpc.mountd; ksmbd.control -s; rpc.nfsd 0; exportfs -ua; sleep 2
        for m in \$(awk '\$2 ~ \"^/run/ts210/exports/\" {print \$2}' /proc/mounts); do umount -l \$m; done; umount /mnt/data
        hdparm -r0 /dev/sda /dev/sda3 /dev/sdb /dev/sdb3; mdadm --readwrite $M" > $W/$c.prep 2>&1
    $S "while :; do dd if=$M of=$M bs=4096 count=64 skip=1000 seek=1000 conv=notrunc,fsync 2>/dev/null; done" >/dev/null 2>&1 &
    i=0; while [ $i -lt 60 ] && [ "$($S cat $D/array_state 2>/dev/null)" != active ]; do i=$((i+1)); done
    echo "INFO: array_state before the cut: $($S cat $D/array_state 2>/dev/null); prep: $(tr '\n' ' ' < $W/$c.prep | cut -c1-200)"
    down $c $p 0; boot $c $p $W/$c-1.img $W/$c-2.img
    if up; then ok "boot after cut"; else bad "no boot after cut"; echo "RESULT-CASE $c $pass $fail"; return; fi
    check "precondition: data mirror left dirty (resync pending)" sh -c "$S cat /proc/mdstat | grep -q 'resync=PENDING'"
    check "old data served" old_data_ok
    timeout 900 $S ts210-split --keep sda --wipe sdb --yes --skip-selftest-check > $W/$c.split 2>&1; rc=$?
    check "split on a dirty mirror finishes (exit 0)" [ $rc -eq 0 ]
    split_done
    down $c $p ;;
  busy)
    $S "cd /mnt/data && exec sleep 600" >/dev/null 2>&1 &
    sleep 3
    timeout 300 $S ts210-split --keep sda --wipe sdb --yes --skip-selftest-check > $W/$c.split 2>&1; rc=$?
    check "refused (exit != 0)" [ $rc -ne 0 ]
    check "says the volume is busy" grep -q busy $W/$c.split
    M=/dev/$($S ls /sys/class/block/sda3/holders)
    check "mirror untouched (sdb3 still in it)" sh -c "$S mdadm --detail $M | grep -q 'active sync.*/dev/sdb3'"
    check "disks read-only again" sh -c "[ \$($S cat /sys/class/block/sda3/ro) = 1 ] && [ \$($S cat /sys/class/block/sdb3/ro) = 1 ]"
    check "old data intact" old_data_ok
    check "file services back" rsync_ok
    down $c $p ;;
  keepbad)
    M=/dev/$($S ls /sys/class/block/sda3/holders)
    $S "hdparm -r0 /dev/sda /dev/sda3 /dev/sdb /dev/sdb3 >/dev/null; mdadm --readwrite $M; mdadm $M --fail /dev/sda3" >/dev/null 2>&1
    timeout 300 $S ts210-split --keep sda --wipe sdb --yes --skip-selftest-check > $W/$c.split 2>&1; rc=$?
    check "refused (exit != 0)" [ $rc -ne 0 ]
    check "says KEEP is not in sync" grep -q 'not an in-sync member' $W/$c.split
    check "the good half (sdb3) still in the array" sh -c "$S mdadm --detail $M | grep -q 'active sync.*/dev/sdb3'"
    check "no data2 made" sh -c "[ \"\$($S e2label /dev/sdb3 2>/dev/null)\" != data2 ]"
    down $c $p ;;
  mismatch)
    timeout 900 $S ts210-split --keep sda --wipe sdb --yes --skip-selftest-check > $W/$c.split 2>&1; rc=$?
    check "refused (exit != 0)" [ $rc -ne 0 ]
    check "says the halves differ" grep -q 'sectors differ' $W/$c.split
    M=/dev/$($S ls /sys/class/block/sda3/holders)
    check "mirror untouched (sdb3 still in it)" sh -c "$S mdadm --detail $M | grep -q 'active sync.*/dev/sdb3'"
    check "no data2 made" sh -c "[ \"\$($S e2label /dev/sdb3 2>/dev/null)\" != data2 ]"
    check "old data intact, services back" sh -c "$S 'cd /mnt/data && sha256sum -c -s -' < $W/full.manifest"
    timeout 900 $S ts210-split --keep sda --wipe sdb --yes --skip-selftest-check --skip-mirror-check > $W/$c.split2 2>&1; rc=$?
    check "--skip-mirror-check (override): check skipped, split finishes" sh -c "[ $rc -eq 0 ] && grep -q 'mirror check skipped' $W/$c.split2 && grep -q 'done: /dev/md' $W/$c.split2"
    down $c $p ;;
  fsbad)
    timeout 900 $S ts210-split --keep sda --wipe sdb --yes --skip-selftest-check > $W/$c.split 2>&1; rc=$?
    check "refused (exit != 0)" [ $rc -ne 0 ]
    check "e2fsck -n found real errors, nothing repaired" grep -q 'found real errors' $W/$c.split
    check "the WIPE half still holds the old copy (md superblock)" $S 'mdadm --examine /dev/sdb3 >/dev/null'
    check "no data2 made" sh -c "[ \"\$($S e2label /dev/sdb3 2>/dev/null)\" != data2 ]"
    timeout 900 $S ts210-split --keep sda --wipe sdb --yes --resume --skip-selftest-check > $W/$c.split2 2>&1; rc=$?
    check "rerun stops at the same place (the damage was not repaired)" sh -c "[ $rc -ne 0 ] && grep -q 'found real errors' $W/$c.split2"
    check "WIPE half still not erased after the rerun" $S 'mdadm --examine /dev/sdb3 >/dev/null'
    down $c $p ;;
  notempty)
    timeout 900 $S ts210-split --keep sda --wipe sdb --yes --skip-selftest-check > $W/$c.split 2>&1
    check "split done first" grep -q 'done: /dev/md' $W/$c.split
    $S 'hdparm -r0 /dev/sdb /dev/sdb3 >/dev/null; umount /mnt/data2; mkdir -p /tmp/d2; mount /dev/sdb3 /tmp/d2 && echo precious > /tmp/d2/precious.txt && umount /tmp/d2 && e2label /dev/sdb3 ""' >/dev/null 2>&1
    timeout 900 $S ts210-split --keep sda --wipe sdb --yes --skip-selftest-check > $W/$c.split2 2>&1; rc=$?
    check "rerun refuses to format a used volume without the label" sh -c "[ $rc -ne 0 ] && grep -q 'not formatting it' $W/$c.split2"
    check "its file is still there" $S 'mkdir -p /tmp/d3; mount -o ro /dev/sdb3 /tmp/d3 && grep -q precious /tmp/d3/precious.txt; r=$?; umount /tmp/d3; exit $r'
    down $c $p ;;
  rwmode)
    timeout 300 $S ts210-split --keep sda --wipe sdb --yes --skip-selftest-check > $W/$c.split 2>&1; rc=$?
    check "precondition: volume mounted read-write" sh -c "$S grep ' /mnt/data ' /proc/mounts | grep -q ' rw,'"
    check "refused while writes are on (asks for DISKS_RO=1)" sh -c "[ $rc -ne 0 ] && grep -q 'DISKS_RO=1' $W/$c.split"
    M=/dev/$($S ls /sys/class/block/sda3/holders)
    check "mirror untouched" sh -c "$S mdadm --detail $M | grep -q 'active sync.*/dev/sdb3'"
    down $c $p ;;
  cut5m)
    $S "ts210-split --keep sda --wipe sdb --yes --skip-selftest-check" > $W/$c.split 2>&1 &
    i=0; while ! grep -q "step 5: new ext4" $W/$c.split && [ $i -lt 4500 ]; do sleep 0.2; i=$((i+1)); done
    check "reached mke2fs" grep -q "step 5: new ext4" $W/$c.split
    down $c $p 0; wait; boot $c $p $W/$c-1.img $W/$c-2.img
    if up; then ok "boot after cut"; else bad "no boot after cut"; echo "RESULT-CASE $c $pass $fail"; return; fi
    check "old data served after the cut" old_data_ok
    check "half-made data2 NOT mounted" sh -c "! $S cat /proc/mounts | grep -q ' /mnt/data2 '"
    timeout 900 $S ts210-split --keep sda --wipe sdb --yes --skip-selftest-check > $W/$c.split2 2>&1; rc=$?
    check "rerun finishes (exit 0)" [ $rc -eq 0 ]
    split_done
    down $c $p ;;
  cut[1-5])
    n=${c#cut}
    $S "TS210_SPLIT_CRASH_AFTER=$n ts210-split --keep sda --wipe sdb --yes --skip-selftest-check" > $W/$c.split 2>&1 &
    # Stop waiting as soon as the split ended without reaching the hook (an error), not after 15 min.
    i=0; while ! grep -q "power cut after step $n" $W/$c.split && ! grep -qE "ERROR|failed \(exit" $W/$c.split && [ $i -lt 600 ]; do sleep 1; i=$((i+1)); done
    check "reached step $n" grep -q "power cut after step $n" $W/$c.split
    down $c $p 0; wait; boot $c $p $W/$c-1.img $W/$c-2.img
    if up; then ok "boot after cut"; else bad "no boot after cut"; tail -30 $W/$c.log; echo "RESULT-CASE $c $pass $fail"; return; fi
    check "old data served after the cut (all files intact)" old_data_ok
    check "half-made data2 NOT mounted" sh -c "! $S cat /proc/mounts | grep -q ' /mnt/data2 '"
    check "old data served from the KEEP disk (sda3), not the stale half" sh -c "[ \"/dev/\$($S ls /sys/class/block/sda3/holders)\" = \"\$($S cat /proc/mounts | awk '\$2==\"/mnt/data\"{print \$1}')\" ]"
    $S 'cat /proc/mdstat; mdadm --examine /dev/sda3 /dev/sdb3 2>&1 | grep -E "^/dev|Raid Devices|Events|Array State"' > $W/$c.md 2>&1
    if [ $n -le 2 ]; then
      check "rerun after step $n without --resume refused (a human decides)" sh -c "$S ts210-split --keep sda --wipe sdb --yes --skip-selftest-check 2>&1 | grep -q -- --resume"
    fi
    timeout 900 $S ts210-split --keep sda --wipe sdb --yes --resume --skip-selftest-check > $W/$c.split2 2>&1; rc=$?
    check "rerun finishes (exit 0)" [ $rc -eq 0 ]
    split_done
    down $c $p ;;
  esac
  [ $fail -eq 0 ] || { echo "--- $c split log:"; cat $W/$c.split $W/$c.split2 2>/dev/null | tail -25; }
  echo "RESULT-CASE $c $pass $fail"
}

CASES=${SPLIT_CASES:-"args clean dirty busy keepbad cut1 cut2 cut3 cut4 cut5 cut5m mismatch fsbad notempty rwmode"}; PAR=${SPLIT_PAR:-3}
i=0; port=2400
for c in $CASES; do
  ( run_case $c $port > $W/case-$c.out 2>&1 ) &
  i=$((i+1)); port=$((port+10))
  [ $((i % PAR)) -eq 0 ] && wait
done
wait
PASS=0; FAIL=0
for c in $CASES; do
  grep -E '^(PASS|FAIL|---)' $W/case-$c.out; grep -A30 '^--- ' $W/case-$c.out | grep -v '^--- ' | grep -vE '^(PASS|FAIL|RESULT)' | sed 's/^/    /' | head -25
  set -- $(sed -n "s/^RESULT-CASE $c //p" $W/case-$c.out); PASS=$((PASS+${1:-0})); FAIL=$((FAIL+${2:-1}))
done
rm -f $W/*.img $W/*.ref; rm -rf $W/*.pull
echo "RESULT: $PASS passed, $FAIL failed (split, $(( $(date +%s) - T0 ))s)"
[ $FAIL -eq 0 ]
