#!/bin/sh
# QEMU tests for the TS-210 image. Runs inside the build container:
#   build/build.sh test         quick: one boot, core checks (for iterating)
#   build/build.sh test full    everything: + degraded mirror and no-disk boots (before deploying)
# Machine: versatilepb + ARM926 + 256 MB = same ARMv5TE userland and RAM as the NAS.
# Disks are laid out like a real TS-210 under QTS: GPT, md 1.0 with bare names, internal bitmap on
# md9/md13, old-style ext4 left with needs_recovery. Proves: boot to SSH, arrays assembled read-only,
# data mounted read-only, rsync serves correct files, firewall loads, disks bit-for-bit unchanged.
set -eu
MODE=${1:-quick}
W=${QEMU_WORK:-/work/qemu}; BD=/work/qemu-base; IMG=/work/output-next/images; K=/work/images
mkdir -p $W $BD; cd $W; rm -f *.log
PASS=0; FAIL=0; T0=$(date +%s); TS=$T0
ok()   { PASS=$((PASS+1)); echo "PASS: $*"; }
bad()  { FAIL=$((FAIL+1)); echo "FAIL: $*"; }
check(){ d=$1; shift; t=$(date +%s); if "$@" >/dev/null 2>&1; then r=ok; else r=bad; fi; t=$(( $(date +%s) - t )); [ $t -ge 10 ] && d="$d [${t}s]"; $r "$d"; }
# The kernel must stay silent: memory, hangs, file system and I/O trouble fail the run even if every check passed.
KBAD='oom-kill|Out of memory|page allocation failure|vmalloc error|WARNING:|BUG:|Oops|Kernel panic|blocked for more|NETDEV WATCHDOG|EXT4-fs error|I/O error|soft lockup'
klog_clean() { for l in $W/*.log; do if grep -aqE "$KBAD" $l; then bad "kernel log clean: ${l##*/}"; grep -aE "$KBAD" $l | head -3 | sed 's/^/  /'; else ok "kernel log clean: ${l##*/}"; fi; done; }
step() { now=$(date +%s); echo "TIME: $1 $((now-TS))s (total $((now-T0))s)"; TS=$now; }

# Test-only SSH key (never a real one): generated once in the build volume and added
# to the guest by an extra initramfs segment.
mkdir -p /work/testkey
[ -f /work/testkey/id_ed25519 ] || ssh-keygen -q -t ed25519 -N "" -C ts210-tests -f /work/testkey/id_ed25519
cp /work/testkey/id_ed25519 /tmp/key; chmod 600 /tmp/key
# This suite takes the key the way users do: tools/add-key.py on the flash image (mtd2-rootfs.bin).
. /src/tests/qemu/test-profile.sh
( cd /tmp/ta && find . | cpio -o -H newc -R 0:0 --quiet ) > $W/test-auth.cpio
HOSTKEY=$(cat /work/testkey/host_key.pub)
# One multiplexed SSH connection per guest: the key exchange on emulated ARM costs seconds.
# Command string (usable inside `sh -c`) for SSH to the guest on a forwarded port.
sshc() { echo "ssh -p $1 -i /tmp/key -o UserKnownHostsFile=/tmp/kh-$1 -o StrictHostKeyChecking=yes -o BatchMode=yes -o ConnectTimeout=5 -o ServerAliveInterval=2 -o ServerAliveCountMax=3 -o ControlMaster=auto -o ControlPath=/tmp/cm-$1 -o ControlPersist=120 root@127.0.0.1"; }
ssh_to() { _sc=$(sshc "$1"); shift; $_sc "$@"; }   # own var name: callers use $c

# Boot exactly what U-Boot would hand over: the xz-compressed initramfs, plus the QEMU kernel's
# modules as a second segment (same version, built from the same config as the NAS kernel).
# Twice: a second run must replace the first key, not add another archive.
ssh-keygen -q -t ed25519 -N "" -f /tmp/oldkey -C replaced-key
python3 -I /src/tools/add-key.py $IMG/mtd2-rootfs.bin /tmp/oldkey.pub --out $W/rootfs-key.bin
python3 -I /src/tools/add-key.py $W/rootfs-key.bin /work/testkey/id_ed25519.pub
cat $W/rootfs-key.bin $K/qemu-modules.cpio.xz $W/test-auth.cpio > test-initrd.cpio.xz

# qemu NAME PORTBASE INITRD DISK... ; ssh = PORTBASE, rsync = PORTBASE+6508 (2222 -> 8730)
qemu() {
  name=$1 port=$2 initrd=$3; shift 3
  echo "[127.0.0.1]:$port $HOSTKEY" > /tmp/kh-$port
  drives=""; n=0
  for d in "$@"; do n=$((n+1)); drives="$drives -drive file=$d,if=none,format=raw,id=d$n -device ide-hd,drive=d$n,bus=ahci.$((n-1))"; done
  QEMU_AUDIO_DRV=none qemu-system-arm -M versatilepb -cpu arm926 -m 256 -nographic -no-reboot \
    -kernel $K/qemu-zImage -dtb $K/qemu-versatile-pb.dtb -initrd "$initrd" -append "console=ttyAMA0 mtdparts=\"mtdram test device:2048k(Kernel),9216k(RootFS1),3072k(RootFS2)\"" \
    -device ich9-ahci,id=ahci $drives -device virtio-rng-pci -device i6300esb \
    -rtc base=2026-12-18T12:00:00 \
    -serial mon:stdio -serial unix:$W/$name.pic,server=on,wait=off \
    -netdev user,id=n0,net=192.168.77.0/24,host=192.168.77.1,dhcpstart=192.168.77.100,hostfwd=tcp:127.0.0.1:$port-192.168.77.2:22,hostfwd=tcp:127.0.0.1:$((port+6508))-192.168.77.2:873,hostfwd=tcp:127.0.0.1:$((port+8000))-192.168.77.2:445,hostfwd=tcp:127.0.0.1:$((port+9000))-192.168.77.2:2049,hostfwd=tcp:127.0.0.1:$((port+3000))-192.168.77.2:2222 \
    -device virtio-net-pci,netdev=n0,romfile= > $W/$name.log 2>&1 &
  echo $! > $W/$name.pid
  # Fake PIC on the guest's second serial port (logs what the guest sends, sends what we write).
  : > $W/$name.piclog
  PIC_WDT=90 PIC_TEMP_PERIOD=15 python3 /src/tests/qemu/fake-pic.py $W/$name.pic $W/$name.piclog $W/$name.picctl > $W/$name.picerr 2>&1 &
}
pic_send() { printf '%s\n' "$2" > $W/$1.picctl; }
pic_got()  { grep -qx "$2" $W/$1.piclog; }   # NAME HEXBYTE
pic_wait() { i=0; while [ $i -lt 30 ]; do pic_got "$1" "$2" && return 0; sleep 1; i=$((i+1)); done; return 1; }
wait_ssh() { i=0; while [ $i -lt 120 ]; do ssh_to $1 true 2>/dev/null && return 0; sleep 3; i=$((i+1)); done; return 1; }
stop_guest() { # NAME PORT
  # Guest reboot over SSH does not reliably end QEMU; give it 10 s, then cut power.
  # A hard power cut is also the harsher case for the "disks unchanged" check.
  pid=$(cat $W/$1.pid); ssh_to $2 'sync; reboot' >/dev/null 2>&1 || true
  i=0; while kill -0 $pid 2>/dev/null && [ $i -lt 10 ]; do sleep 1; i=$((i+1)); done
  kill $pid 2>/dev/null || true; wait $pid 2>/dev/null || true
  ssh -O exit -o ControlPath=/tmp/cm-$2 x 2>/dev/null || true
}
changed_sectors() { # REF NEW: print changed sector ranges and the partition table
  cmp -l "$1" "$2" | awk '{b=int(($1-1)/512); if (NR==1 || b!=last+1) {if (NR>1) print "  changed sectors " start "-" last; start=b} last=b} END{if (NR) print "  changed sectors " start "-" last}' | head -20
  sfdisk -d "$2" | grep start
}

storage_wait() { i=0; while [ $i -lt 90 ]; do ssh_to $1 test -f /run/ts210/storage-done 2>/dev/null && return 0; sleep 2; i=$((i+1)); done; return 1; }
services_wait() { p=${1:-2222}; i=0; while [ $i -lt 60 ]; do rsync rsync://127.0.0.1:$((p+6508))/ 2>/dev/null | grep -q Movie && smbclient -N -p $((p+8000)) -L //127.0.0.1 2>/dev/null | grep -q Movie && return 0; sleep 1; i=$((i+1)); done; return 1; }

# --- 1. QNAP-like disks; cached until the setup script, layout or image tools change ---
R=EBD0A0A2-B9E5-4433-87C0-68B6B72699C7
LAYOUT="label: gpt\nfirst-lba: 34\nstart=40,size=64M,type=$R\n,64M,$R\n,352M,$R\n,,$R\n"
# Only what writes the test disks matters (the setup script, the layout, mdadm and mke2fs versions),
# not the whole image: an unrelated change no longer rebuilds them, and every suite can start at once.
TOOLS=$(grep -h -E '^(MDADM|E2FSPROGS)_VERSION *=' /work/buildroot-*/package/mdadm/mdadm.mk /work/buildroot-*/package/e2fsprogs/e2fsprogs.mk)
[ -n "$TOOLS" ] || { echo "cannot read mdadm/e2fsprogs versions"; exit 1; }
KEY=$( { cat /src/tests/qemu/setup-overlay/etc/init.d/S29zz-testsetup; printf "$LAYOUT"; echo "$TOOLS"; } | sha256sum | cut -c1-16)
if [ -f $BD/base-$KEY.d1 ] && [ -f $BD/base-$KEY.manifest ]; then
  ok "setup: cached disks ($KEY)"
else
  rm -f $BD/base-*; : > s1.img; : > s2.img; truncate -s 512M s1.img s2.img  # always start from zeroed disks
  for d in s1.img s2.img; do printf "$LAYOUT" | sfdisk -q $d; done
  ( cd /src/tests/qemu/setup-overlay && find . | cpio -o -H newc --quiet ) > setup-extra.cpio
  cat test-initrd.cpio.xz setup-extra.cpio > setup-initrd.cpio
  qemu setup 2222 setup-initrd.cpio s1.img s2.img
  ( sleep 900; kill "$(cat setup.pid)" 2>/dev/null ) & WD=$!   # watchdog: setup must not hang the suite
  wait "$(cat setup.pid)" || true; kill $WD 2>/dev/null || true
  sed -n '/SETUP-MANIFEST-BEGIN/,/SETUP-MANIFEST-END/p' setup.log | grep -v SETUP-MANIFEST | tr -d '\r' > m.tmp
  if [ -s m.tmp ] && ! grep -q SETUP-FAILED setup.log; then
    mv s1.img $BD/base-$KEY.d1; mv s2.img $BD/base-$KEY.d2; mv m.tmp $BD/base-$KEY.manifest
    ok "setup: arrays built, $(wc -l < $BD/base-$KEY.manifest) files"
  else bad "setup failed"; tail -40 setup.log; exit 1; fi
fi
cp $BD/base-$KEY.manifest manifest.txt
# "disks" mode: only make sure the cached disks exist (make test-disks, first step of make verify).
[ "$MODE" = disks ] && { echo "RESULT: $PASS passed, $FAIL failed (disks $KEY)"; exit 0; }
# Only the Movie folder is shared by default (SHARES in ts210.conf); compare against that subset.
grep ' ./Movie/' manifest.txt | sed 's# ./Movie/# ./#' > movie.manifest
fresh() { cp --sparse=always $BD/base-$KEY.d1 "$1"; [ -z "${2:-}" ] || cp --sparse=always $BD/base-$KEY.d2 "$2"; }
check "shipped defaults: no password-less access (SMB_GUEST=0, RSYNC=0), no fixed MAC" sh -c "xz -dc $IMG/rootfs.cpio.xz | cpio -i --quiet --to-stdout etc/ts210.conf ./etc/ts210.conf 2>/dev/null > shipped.conf; grep -qx SMB_GUEST=0 shipped.conf && grep -qx RSYNC=0 shipped.conf && grep -qx MAC= shipped.conf"
check "shipped image: no SSH login key, no host key" sh -c "xz -dc $IMG/rootfs.cpio.xz | cpio -t --quiet > shipped.lst && grep -q etc/ts210.conf shipped.lst && ! grep -E 'authorized_keys|_host_key' shipped.lst"
step setup
if [ "$MODE" = rw ]; then . /src/tests/qemu/rw-tests.sh; klog_clean; echo "RESULT: $PASS passed, $FAIL failed ($MODE, $(( $(date +%s) - T0 ))s)"; [ $FAIL -eq 0 ]; exit; fi

# --- 2. Normal boot, both disks ---
fresh d1.img d2.img; cp --sparse=always d1.img d1.ref; cp --sparse=always d2.img d2.ref
qemu boot 2222 test-initrd.cpio.xz d1.img d2.img
if wait_ssh 2222; then step "boot to ssh"; ok "ssh with key + pinned host key"; else bad "no ssh"; tail -60 boot.log; exit 1; fi
S=$(sshc 2222)
check "storage finished in background" storage_wait 2222
check "file services up (rsync, smb)" services_wait 2222
# Fail fast: without file services most later checks would only wait for their timeouts.
if ! services_wait 2222; then
  $S 'ls /run/ts210; nft -c -f /run/nftables.conf 2>&1 | head -5' 2>&1 | sed 's/^/INFO: /'
  echo "RESULT: $PASS passed, $((FAIL+1)) failed (aborted: file services did not come up)"
  stop_guest boot 2222; exit 1
fi
check "only the swap and data arrays assembled (partitions 2, 3); QTS system arrays 1, 4 left alone" sh -c "[ \$($S grep -c '^md.*raid1' /proc/mdstat) -eq 2 ] && ! $S grep -qE 'sd[a-z][14]\\[' /proc/mdstat"
check "partitions 1 and 4 (internal md bitmap) got no writes at all" $S 'for p in sda1 sda4 sdb1 sdb4; do set -- $(cat /sys/class/block/$p/stat); [ "$5" = 0 ] || exit 1; done'
check "disks read-only at block level" sh -c "[ \$($S cat /sys/block/sda/ro) = 1 ] && [ \$($S cat /sys/class/block/sda3/ro) = 1 ]"
check "all md arrays read-only" sh -c "! $S grep -E '^md' /proc/mdstat | grep -v read-only | grep -q ."
check "/mnt/data mounted ro" sh -c "$S grep ' /mnt/data ' /proc/mounts | grep -q ' ro,'"
check "write to /mnt/data refused" sh -c "$S true && ! $S touch /mnt/data/x"
check "kernel keeps 16 MB free for atomic allocations, as QTS (ksmbd under load)" sh -c "[ \$($S cat /proc/sys/vm/min_free_kbytes) -eq 16384 ]"
check "SMB caps what a client may queue (256 credits = 16 MB, 4 MB I/O): full-speed writes ran it out of memory" sh -c "$S grep -q \"smb2 max credits = 256\" /etc/ksmbd/ksmbd.conf && $S grep -q \"smb2 max write = 4M\" /etc/ksmbd/ksmbd.conf"
check "write cache flushed small and often, as QTS (dirty_ratio 5, writeback 1 s)" sh -c "[ \$($S cat /proc/sys/vm/dirty_ratio) = 5 ] && [ \$($S cat /proc/sys/vm/dirty_writeback_centisecs) = 100 ]"
check "state log writes a line every 5 s (memory, cache, disks, NIC drops)" sh -c "sleep 6; $S 'grep -c \"dirty=.*sda=.*rx_discard=\" /run/ts210/statlog' | awk '{exit !(\$1 >= 2)}'"
check "password logins disabled (dropbear -s)" sh -c "$S ps | grep dropbear | grep -q -- ' -s'"
check "MAC set for WoL" sh -c "$S ip link show eth0 | grep -q $TESTMAC"
check "MAC: factory address found in a NAS Config image (config file and raw copy, other MACs ignored)" $S 'head -c 47700 /dev/zero > /tmp/nc; printf "Gateway = 1.2.3.4\nMac Addresss = 00:08:9B:AA:BB:CC\n[Samba]\nx=00:50:43:01:02:03\n" >> /tmp/nc; head -c 9999 /dev/zero >> /tmp/nc; printf "00:08:9B:AA:BB:CC\0" >> /tmp/nc; [ "$(/usr/libexec/ts210-mac /tmp/nc)" = 00:08:9b:aa:bb:cc ]'
check "MAC: two different factory addresses, or none -> refused" $S 'printf "00:08:9B:AA:BB:CD\n" >> /tmp/nc; ! /usr/libexec/ts210-mac /tmp/nc && echo nothing > /tmp/nc && ! /usr/libexec/ts210-mac /tmp/nc; r=$?; rm -f /tmp/nc; exit $r'
check "add-key.py: the key added last is in, the replaced one is gone" $S 'grep -q ts210-tests /root/.ssh/authorized_keys && ! grep -q replaced-key /root/.ssh/authorized_keys' 
rm -rf pulled; mkdir pulled
check "rsync pull (Movie share)" rsync -a rsync://127.0.0.1:8730/Movie/ pulled/
check "checksums match" sh -c "cd pulled && sha256sum -c --quiet ../movie.manifest"
check "rsync: only listed shares offered (no Priv, no .qpkg)" sh -c "rsync rsync://127.0.0.1:8730/ | grep -q Movie && ! rsync rsync://127.0.0.1:8730/ | grep -qE 'Priv|qpkg|Soft'"
check "rsync: cannot reach Priv through a share" sh -c "! rsync rsync://127.0.0.1:8730/Movie/../Priv/secret.txt /tmp/x 2>/dev/null"
check "firewall ruleset (from ts210.conf) loads" $S "/etc/init.d/S80ts210-firewall gen | nft -f -"
check "ssh still works with firewall" $S true
check "rsync still works with firewall" rsync rsync://127.0.0.1:8730/Movie/
check "smb still works with firewall" smbclient -N -p 10222 -L //127.0.0.1
$S 'FW_NETS=10.9.9.0/24 /etc/init.d/S80ts210-firewall gen > /tmp/deny.nft; (sleep 60; /etc/init.d/S80ts210-firewall start) >/dev/null 2>&1 & nft -f /tmp/deny.nft' >/dev/null 2>&1
sleep 1
echo "INFO: ruleset during deny test: $($S nft list ruleset 2>&1 | grep saddr | tr -s " ")"
check "firewall: client outside LAN_NETS is refused (rsync)" sh -c "! timeout 8 rsync rsync://127.0.0.1:8730/ >/dev/null 2>&1"
check "firewall: client outside LAN_NETS is refused (smb)" sh -c "! timeout 8 smbclient -N -p 10222 -L //127.0.0.1 >/dev/null 2>&1"
# SSH from the fallback subnet stays open under any LAN_NETS: restore at once (the 60 s timer is a backstop).
ssh -O exit -o ControlPath=/tmp/cm-2222 x 2>/dev/null || true
check "firewall: SSH from the fallback subnet works under a foreign LAN_NETS" wait_ssh 2222
$S '/etc/init.d/S80ts210-firewall start' >/dev/null 2>&1
check "firewall: default ruleset back, rsync works again" rsync rsync://127.0.0.1:8730/Movie/

step "firewall section"
# --- board daemon (fake PIC) ---
check "ts210d running" sh -c "$S pidof ts210d"
check "PIC: watchdog off sent (0x67)" pic_wait boot 67
check "PIC: auto power-on after outage enabled (0x48)" pic_wait boot 48
check "PIC: auto power-on never disabled (no 0x49)" sh -c "! grep -qx 49 $W/boot.piclog"
check "PIC: WoL/EuP/RTC commands NOT sent by default (QTS does not send them on 88F6281)" sh -c "! grep -qxE 'f0|f2|f4' $W/boot.piclog"
# The fan moves one step per temperature event (hysteresis as in Debian's ts219.lua).
pic_send boot "temp 70"; for i in 1 2 3 4 5; do pic_send boot c6; sleep 1; done
check "PIC: hot (70 C) -> fan climbs to full (0x35)" pic_wait boot 35
pic_send boot "temp 40"; pic_send boot a8
# Under load (parallel suites) the step down can take longer: wait up to 15 s for it.
# Look at the step right after full: a periodic event may already have moved the fan one further.
fan_down() { i=0; while [ $i -lt 15 ]; do [ "$(grep -E '^3[0-5]$' $W/boot.piclog | awk 'p == 35 {n = $1} {p = $1} END {print n}')" = 34 ] && return 0; sleep 1; i=$((i+1)); done; return 1; }
check "PIC: cooler (40 C) -> fan steps down to high (0x34) after full" fan_down
check "PIC: periodic temperature events handled (fan set at least once before the test)" sh -c "grep -qE '^3[1-5]\$' $W/boot.piclog"
$S /usr/libexec/ts210-alert Fail /dev/md0 >/dev/null 2>&1
check "alert hook -> status LED red blinking (0x54)" pic_wait boot 54
# The real path smartd -> -M exec -> ts210-alert (not only the hook called by hand): a test message.
$S 'printf "%s\n" "/dev/sda -H -n standby,q -m <nomailer> -M test -M exec /usr/libexec/ts210-alert" > /tmp/sd-test.conf; timeout 60 smartd -q onecheck -c /tmp/sd-test.conf' > /tmp/smartd-test.out 2>&1 || true
check "smartd -M exec reaches ts210-alert (test message logged)" $S 'i=0; while [ $i -lt 10 ]; do grep ts210-alert /var/log/messages | grep -q SMART && exit 0; sleep 1; i=$((i+1)); done; exit 1'
# Overheat: 80 C+ arms the poweroff (logged, red blink), cooling down within the grace cancels it.
pic_send boot "temp 85"; pic_send boot 39
check "PIC: 80 C+ -> overheat poweroff armed (logged)" $S 'i=0; while [ $i -lt 20 ]; do grep -q "powering off in 120 s unless it cools down" /var/log/messages && exit 0; sleep 1; i=$((i+1)); done; exit 1'
pic_send boot "temp 40"; pic_send boot a8
check "PIC: cooled down in time -> overheat poweroff cancelled" $S 'i=0; while [ $i -lt 20 ]; do grep -q "cooled down, poweroff cancelled" /var/log/messages && exit 0; sleep 1; i=$((i+1)); done; exit 1'
check "PIC: cancelled overheat sent no poweroff guard (0x69)" sh -c "! grep -qx 69 $W/boot.piclog"

step "PIC section"
# --- file services ---
check "smb: Movie share listed" sh -c "smbclient -N -p 10222 -L //127.0.0.1 2>/dev/null | grep -q Movie"
check "smb: Priv/Soft/.qpkg not shared" sh -c "! smbclient -N -p 10222 -L //127.0.0.1 2>/dev/null | grep -qE 'Priv|Soft|qpkg'"
rm -f /tmp/smb-film.mkv
smbclient -N -p 10222 //127.0.0.1/Movie -c 'get film.mkv /tmp/smb-film.mkv' >/dev/null 2>&1
check "smb: file read over SMB matches checksum" sh -c "grep ' ./Movie/film.mkv\$' manifest.txt | sed 's# ./Movie/film.mkv# /tmp/smb-film.mkv#' | sha256sum -c --quiet"
check "smb: write refused (read-only share)" sh -c "smbclient -N -p 10222 //127.0.0.1/Movie -c 'put /etc/hostname x.txt' 2>&1 | grep -qE 'NT_STATUS_(ACCESS_DENIED|MEDIA_WRITE_PROTECTED|NETWORK_ACCESS_DENIED)'"
check "nfs: off by default (NFS=0): no nfsd, no exports" $S '! grep -q ^nfsd /proc/modules && ! pidof rpc.mountd && ! test -s /etc/exports'
check "nfs: port 2049 not opened by the firewall" $S '! nft list ruleset | grep -q 2049'

step "file services section"
# --- robustness ---
check "clock: RTC 12:00 local (UTC+3) -> system 09:xx UTC" sh -c "[ \$($S date -u +%Y-%m-%d) = 2026-12-18 ] && [ \$($S date -u +%H) = 09 ]"
check "file services loaded as modules (ksmbd) like on the NAS" sh -c "$S 'grep -q ^ksmbd /proc/modules'"
check "watchdog daemon feeding /dev/watchdog" sh -c "$S 'pidof watchdog'"
check "smartd running" sh -c "$S 'pidof smartd'"
check "watchdog feeder shielded from the OOM killer (-1000)" $S '[ "$(cat /proc/$(pidof watchdog)/oom_score_adj)" = -1000 ]'
check "no respawn storm (services restarted < 25 times in total)" sh -c "[ \$($S 'grep -c \"Scheduling for restart\" /var/log/messages') -lt 25 ]"
check "/tmp capped at 32 MB" sh -c "$S df -k /tmp | awk 'NR==2{exit !(\$2<=33000)}'"
$S 'dd if=/dev/zero of=/tmp/fill bs=1M count=64 2>/dev/null; true' || true
check "ssh alive with /tmp full" $S true
$S rm -f /tmp/fill
$S 'kill $(pidof rsync)' >/dev/null 2>&1 || true; sleep 8
check "rsync daemon respawned after kill" rsync rsync://127.0.0.1:8730/
$S 'kill $(pidof dropbear)' >/dev/null 2>&1 || true; ssh -O exit -o ControlPath=/tmp/cm-2222 x 2>/dev/null || true; sleep 3
check "ssh back after dropbear killed (respawn)" wait_ssh 2222
smb_back() { $S 'kill $(pidof ksmbd.mountd)' >/dev/null 2>&1; sleep 2; i=0; while [ $i -lt 30 ]; do smbclient -N -p 10222 -L //127.0.0.1 2>/dev/null | grep -q Movie && return 0; sleep 1; i=$((i+1)); done; return 1; }
check "smb daemon respawned after kill" smb_back
check "PIC watchdog never fired (0x67 sent in time)" sh -c "! grep -q WDT-FIRED $W/boot.piclog"
step "robustness section"
echo "INFO: memory (kB): $($S free | awk '/Mem/{print $2" total, "$4" free"}'), processes: $($S ps | wc -l)"
# --- remote update tool on a RAM-backed MTD laid out like the NAS flash (Kernel 2 MiB, RootFS1 9 MiB) ---
$S 'mkdir -p /tmp/upd /tmp/fb'
for f in uImage mtd2-rootfs.bin SHA256SUMS; do $S "cat > /tmp/upd/$f" < $IMG/$f; done
$S 'cat > /tmp/mtdcmp; chmod +x /tmp/mtdcmp' < /src/tests/qemu/guest/mtdcmp
$S 'cat > /tmp/fb/flashcp; chmod +x /tmp/fb/flashcp' < /src/tests/qemu/guest/fake-flashcp
check "mtd: /dev/mtd char devices for Kernel and RootFS1" $S 'grep -q Kernel /proc/mtd && grep -q RootFS1 /proc/mtd && test -c /dev/mtd0 && test -c /dev/mtd1'
check "ts210-update: writes and verifies Kernel + RootFS1" $S 'ts210-update /tmp/upd'
check "ts210-update: flash holds exactly the new images" $S '/tmp/mtdcmp Kernel /tmp/upd/uImage && /tmp/mtdcmp RootFS1 /tmp/upd/mtd2-rootfs.bin'
# /tmp is 32 MiB: the real update needs ~22 (one build + backup); the 2nd test build lives in /root.
# Rollback: a second build whose kernel write fails must leave the FIRST images on the flash.
$S 'mkdir -p /root/upd2 && cp /tmp/upd/uImage /tmp/upd/mtd2-rootfs.bin /root/upd2/ && printf "\001" | dd of=/root/upd2/mtd2-rootfs.bin bs=1 seek=9437183 conv=notrunc 2>/dev/null && cd /root/upd2 && sha256sum uImage mtd2-rootfs.bin > SHA256SUMS'
rc=0; $S 'PATH=/tmp/fb:$PATH ts210-update /root/upd2' > /tmp/upd2.out 2>&1 || rc=$?; echo "rc=$rc" >> /tmp/upd2.out   # set -e: expected failure
check "ts210-update: failed kernel write -> exit 1 and rollback done" sh -c "grep -q 'rc=1' /tmp/upd2.out && grep -q 'injected failure' /tmp/upd2.out && grep -q 'rollback done' /tmp/upd2.out"
grep -q 'rollback done' /tmp/upd2.out || sed 's/^/INFO: upd2: /' /tmp/upd2.out
check "ts210-update: after rollback RootFS1 is the previous image again" $S '/tmp/mtdcmp RootFS1 /tmp/upd/mtd2-rootfs.bin && ! /tmp/mtdcmp RootFS1 /root/upd2/mtd2-rootfs.bin'
$S 'printf x >> /tmp/upd/mtd2-rootfs.bin'
check "ts210-update: refuses a tampered image (checksum)" sh -c "$S 'ts210-update /tmp/upd' 2>&1 | grep -q 'checksums do not match'"
check "ts210-update: stopped the file services while writing, they are back after it" sh -c "$S 'grep -q \"stopping SMB\" /var/log/messages && test ! -e /run/ts210/updating'"
check "ts210-update: SMB and rsync answer again" services_wait 2222
$S 'rm -rf /tmp/upd'
# --- network: DHCP lease plus the fixed fallback address; ts210-config on the RAM MTD (RootFS2) ---
check "net: DHCP address (slirp 192.168.77.100) and fallback 192.168.77.2 both on eth0" $S 'ip -4 addr show eth0 | grep -q "inet 192.168.77.100/" && ip -4 addr show eth0 | grep -q "inet 192.168.77.2/24"'
check "net: hostname ts210" sh -c "[ \"\$($S hostname)\" = ts210 ]"
check "config: boot with an empty RootFS2 -> defaults" $S 'ts210-config status | grep -c "empty or invalid" | grep -qx 2 && [ ! -e /etc/ts210.local ]'
check "config: unknown key refused" sh -c "! $S 'ts210-config set BOGUS=1'"
check "config: shell code in a value refused" sh -c "! $S \"ts210-config set 'NFS_HOSTS=\\\$(id)'\" && ! $S 'test -s /etc/ts210.local'"
check "config: LOG_HOST applied live (syslogd -R)" $S 'ts210-config set LOG_HOST=10.9.9.9 && ts210-config apply >/dev/null && ps | grep "[s]yslogd" | grep -q -- "-R 10.9.9.9"; r=$?; ts210-config unset LOG_HOST; ts210-config apply >/dev/null; exit $r'
check "config: invalid LOG_HOST refused" sh -c "! $S ts210-config set LOG_HOST=not-an-ip"
check "config: set + save" $S 'ts210-config set NFS_HOSTS="10.1.2.3 10.1.2.4" SPINDOWN=60 && ts210-config save'
check "config: saved to slot 0 as #1" $S 'ts210-config status | grep -q "slot 0: #1"'
$S 'cp /root/.ssh/authorized_keys /tmp/ak.orig && echo "ssh-ed25519 AAAAtestkey extra" >> /root/.ssh/authorized_keys && ts210-config save' >/dev/null 2>&1
check "config: next save goes to the other slot (#2 in slot 1)" $S 'ts210-config status | grep -q "slot 1: #2"'
check "config: load restores ts210.local and the SSH keys" $S 'rm /etc/ts210.local && cp /tmp/ak.orig /root/.ssh/authorized_keys && ts210-config load && grep -q "^NFS_HOSTS=.10.1.2.3 10.1.2.4.$" /etc/ts210.local && grep -q AAAAtestkey /root/.ssh/authorized_keys'
check "config: the SSH host key is saved and restored" $S 'H=/etc/dropbear/dropbear_ed25519_host_key; cp $H /tmp/hk && rm $H && ts210-config load && cmp $H /tmp/hk; r=$?; cp /tmp/hk $H; chmod 600 $H; rm -f /tmp/hk; exit $r'
check "config: scripts see the saved values" sh -c "[ \"\$($S '. /etc/ts210.conf; echo \$SPINDOWN \$NFS_HOSTS')\" = '60 10.1.2.3 10.1.2.4' ]"
# Power cut in the middle of the next save: the newest slot is damaged -> the previous one is used.
$S 'D=$(awk -F: "/RootFS2/ {print \"/dev/\" \$1}" /proc/mtd); ES=$(cat /sys/class/mtd/${D#/dev/}/erasesize); printf garbage | dd of=$D bs=1 seek=$((ES + 600)) conv=notrunc 2>/dev/null' >/dev/null 2>&1
check "config: damaged newest slot -> previous save (#1, slot 0) is loaded" $S 'cp /tmp/ak.orig /root/.ssh/authorized_keys && ts210-config status | grep -q "slot 1: empty or invalid" && ts210-config load | grep -q "#1 from slot 0" && ! grep -q AAAAtestkey /root/.ssh/authorized_keys'
check "config: saving again after that works (#2 into slot 1)" $S 'ts210-config save && ts210-config status | grep -q "slot 1: #2"'
check "config: save refuses an invalid ts210.local; load brings the saved one back" $S 'printf "NFS_HOSTS=x\nnot_a_setting here\n" > /etc/ts210.local && ! ts210-config save && ts210-config load && ! grep -q not_a_setting /etc/ts210.local'
check "config: reset erases both slots" $S 'ts210-config reset --yes && ts210-config status | grep -c "empty or invalid" | grep -qx 2'
check "config: apply reloads the firewall, SSH survives" $S 'ts210-config apply | grep -q "firewall, log target and shares reloaded"'
$S 'rm -f /etc/ts210.local /run/ts210-config.unsaved; cp /tmp/ak.orig /root/.ssh/authorized_keys' >/dev/null 2>&1
check "config: show works on a fresh system" $S 'ts210-config show | grep -q "IP=dhcp"'
check "config: unquoted value with a space refused (would run a command)" $S 'printf "NFS_HOSTS=10.0.0.5 10.0.0.6\n" > /etc/ts210.local; ! ts210-config save; rc=$?; rm -f /etc/ts210.local; exit $rc'
check "config: 'SMB=1 reboot' refused" $S 'printf "SMB=1 reboot\n" > /etc/ts210.local; ! ts210-config save; rc=$?; rm -f /etc/ts210.local; exit $rc'
check "config: CRLF line ends refused" $S 'printf "IP=dhcp\r\n" > /etc/ts210.local; ! ts210-config save; rc=$?; rm -f /etc/ts210.local; exit $rc'
check "config: bad values refused (LAN_NETS, FALLBACK_IP, IP, MAC)" $S '! ts210-config set LAN_NETS=banana && ! ts210-config set FALLBACK_IP= && ! ts210-config set IP=1.2.3 && ! ts210-config set MAC=zz && [ ! -s /etc/ts210.local ]'
check "config: TZ in the default format can be set" $S 'ts210-config set "TZ=<+04>-4" && grep -q "^TZ=.<+04>-4.$" /etc/ts210.local && rm -f /etc/ts210.local'
check "firewall: SSH from the fallback subnet allowed even with a foreign LAN_NETS" $S 'FW_NETS=10.9.9.0/24 /etc/init.d/S80ts210-firewall gen | grep "tcp dport 22 accept" | grep -v "dport {" | grep -q "192.168.77.0/24"'
check "config: save refuses authorized_keys without a key" $S 'cp /root/.ssh/authorized_keys /tmp/ak.k && : > /root/.ssh/authorized_keys && ts210-config set SPINDOWN=30 && ! ts210-config save; rc=$?; cp /tmp/ak.k /root/.ssh/authorized_keys; rm -f /etc/ts210.local; exit $rc'
check "config: load keeps the image's keys and adds the saved ones" $S 'cp /root/.ssh/authorized_keys /tmp/ak.k && echo "ssh-ed25519 AAAAsavedkey s" >> /root/.ssh/authorized_keys && ts210-config save && cp /tmp/ak.k /root/.ssh/authorized_keys && echo "ssh-ed25519 AAAAnewimagekey n" >> /root/.ssh/authorized_keys && ts210-config load && grep -q AAAAsavedkey /root/.ssh/authorized_keys && grep -q AAAAnewimagekey /root/.ssh/authorized_keys; rc=$?; cp /tmp/ak.k /root/.ssh/authorized_keys; ts210-config reset --yes; exit $rc'
check "dhcp hook: renew with a new address swaps it, fallback stays" $S 'interface=eth0 ip=192.168.77.150 mask=24 router=192.168.77.1 /usr/libexec/ts210-dhcp renew && ip -4 addr show eth0 | grep -q "inet 192.168.77.150/" && ! ip -4 addr show eth0 | grep -q "inet 192.168.77.100/" && ip -4 addr show eth0 | grep -q "inet 192.168.77.2/24"'
check "dhcp hook: deconfig removes only the DHCP address" $S 'interface=eth0 /usr/libexec/ts210-dhcp deconfig && ! ip -4 addr show eth0 | grep -q "inet 192.168.77.150/" && ip -4 addr show eth0 | grep -q "inet 192.168.77.2/24"'
check "dhcp hook: lease equal to the fallback address, then deconfig: fallback stays" $S 'interface=eth0 ip=192.168.77.2 mask=24 /usr/libexec/ts210-dhcp bound && interface=eth0 /usr/libexec/ts210-dhcp deconfig && ip -4 addr show eth0 | grep -q "inet 192.168.77.2/24"'
check "dhcp hook: nak and leasefail keep the fallback" $S 'interface=eth0 /usr/libexec/ts210-dhcp nak && interface=eth0 /usr/libexec/ts210-dhcp leasefail && ip -4 addr show eth0 | grep -q "inet 192.168.77.2/24"'
$S 'interface=eth0 ip=192.168.77.100 mask=24 router=192.168.77.1 /usr/libexec/ts210-dhcp bound' >/dev/null 2>&1
check "ssh still works after the config tests" $S true
# --- any network: mDNS + link-local; buttons; key pairing; SMB users; SSH keys; clock ---
check "net: link-local 169.254.x.x address (zcip) next to DHCP and fallback" sh -c "$S ip -4 addr show eth0 | grep -q 'inet 169.254\.'"
check "mdns: mdnsd runs and announces ssh and smb" $S 'pidof mdnsd && ls /etc/mdns.d/ | grep -q ssh && test -f /etc/mdns.d/smb.service'
mdns_a() { $S 'mquery -i eth0 -t 1 -w 3 ts210.local 2>&1'; }
echo "INFO: mquery ts210.local: $(mdns_a | tr '\n' ' ' | cut -c1-300)"
# A query to UDP 5353 from another port is answered by unicast ("legacy unicast" in RFC 6762).
# The announced address (DHCP / link-local, never the fallback) cannot be queried from inside the
# guest (mdnsd does not hear itself, slirp has no second host): checked on the hardware instead,
# from another computer: dns-sd -G v4 ts210.local.
check "mdns: exactly one mdnsd, started with our settings" $S 'p=$(pidof mdnsd); [ "$(echo $p | wc -w)" = 1 ] && tr "\000" "\n" < /proc/$p/environ | grep -q MDNSD_IGNORE_IPV4='
check "mdns: no name conflicts with itself (no renaming loop)" sh -c "! $S grep -q 'conflicting name' /var/log/messages && ! grep -aq 'conflicting name' $W/boot.log"
check "firewall: mDNS, link-local SSH in the ruleset" $S 'nft list ruleset | grep -q "udp dport 5353" && nft list ruleset | grep "tcp dport 22 accept" | grep -v "dport {" | grep -q 169.254.0.0/16'
check "firewall: no pairing port 2222 normally" sh -c "! $S nft list ruleset | grep -q 2222"
# Buttons: feed gpio-keys events (16-byte input_event) through a FIFO to a second ts210-buttons.
$S 'cat > /tmp/evsend; chmod +x /tmp/evsend' < /src/tests/qemu/guest/evsend
$S 'mkfifo /tmp/ev; (sleep 100000 > /tmp/ev 2>/dev/null < /dev/null &); mkdir -p /tmp/fb2; printf "#!/bin/sh\necho rebooted > /tmp/rebooted\n" > /tmp/fb2/reboot; chmod +x /tmp/fb2/reboot; (PATH=/tmp/fb2:$PATH /usr/libexec/ts210-buttons /tmp/ev > /dev/null 2>&1 &); sleep 1; exec 7>/tmp/ev; /tmp/evsend 133 1 >&7; /tmp/evsend 133 0 >&7; sleep 1' >/dev/null 2>&1
check "buttons: short USB Copy press only logged" $S 'grep -q "USB Copy pressed" /var/log/messages && [ ! -e /run/ts210-pair.active ]'
$S 'exec 7>/tmp/ev; /tmp/evsend 133 1 >&7; sleep 6; /tmp/evsend 133 0 >&7; sleep 3' >/dev/null 2>&1
pair_open() { $S 'test -e /run/ts210-pair.active && nft list ruleset | grep -q 2222' && pic_wait boot 61; }
check "pairing: USB Copy held 5 s opens pairing (port 2222 in firewall, USB LED blinks)" pair_open
[ -f /tmp/pairkey ] || ssh-keygen -q -t ed25519 -N '' -f /tmp/pairkey -C pair-test
printf '#!/bin/sh\necho\n' > /tmp/askpass; chmod +x /tmp/askpass
pairssh() { SSH_ASKPASS=/tmp/askpass SSH_ASKPASS_REQUIRE=force DISPLAY=x setsid ssh -p 5222 -o UserKnownHostsFile=/dev/null -o StrictHostKeyChecking=no -o PubkeyAuthentication=no -o ConnectTimeout=5 "$@"; }
no_root_pair() { ! pairssh root@127.0.0.1 true < /dev/null; }
garbage_pair() { echo 'not a key' | pairssh pair@127.0.0.1 >/dev/null 2>&1; sleep 3; $S 'grep -q "rejected: not a single valid public key" /var/log/messages && test -e /run/ts210-pair.active'; }
key_pair() { pairssh pair@127.0.0.1 < /tmp/pairkey.pub 2>/dev/null | grep -q received; }
closed_pair() { ! pairssh pair@127.0.0.1 true < /dev/null; }
check "pairing: root login is not possible on 2222" no_root_pair
pair_on_22() { ! SSH_ASKPASS=/tmp/askpass SSH_ASKPASS_REQUIRE=force DISPLAY=x setsid ssh -p 2222 -o UserKnownHostsFile=/dev/null -o StrictHostKeyChecking=no -o PubkeyAuthentication=no -o ConnectTimeout=5 pair@127.0.0.1 true < /dev/null; }
check "pairing: 'pair' with a blank password cannot log in on the main SSH (22)" pair_on_22
check "pairing: garbage is rejected, mode stays open" garbage_pair
second_refused() { pairssh pair@127.0.0.1 < /tmp/pairkey.pub 2>/dev/null | grep -q REFUSED; }
check "pairing: a public key sent as pair is accepted" key_pair
check "pairing: a second key while one waits is refused" second_refused
check "pairing: not added before the button confirms" sh -c "! $S grep -q pair-test /root/.ssh/authorized_keys"
$S 'exec 7>/tmp/ev; /tmp/evsend 133 1 >&7; /tmp/evsend 133 0 >&7' >/dev/null 2>&1
sleep 4
check "pairing: key added, saved, mode closed, 2222 gone" $S 'grep -q pair-test /root/.ssh/authorized_keys && ts210-config status | grep -q "#" && [ ! -e /run/ts210-pair.active ] && ! nft list ruleset | grep -q 2222 && grep -q "^pair:\*:" /etc/shadow'
$S 'grep -E "ts210-pair|buttons" /var/log/messages | tail -12' 2>/dev/null | sed 's/^/INFO: pairlog: /'
check "pairing: the new key logs in as root" ssh -p 2222 -i /tmp/pairkey -o IdentitiesOnly=yes -o UserKnownHostsFile=/tmp/kh-2222 -o BatchMode=yes root@127.0.0.1 true
check "pairing: after closing, 2222 refuses" closed_pair
$S 'exec 7>/tmp/ev; /tmp/evsend 408 1 >&7; sleep 11; /tmp/evsend 408 0 >&7; sleep 3' >/dev/null 2>&1
check "buttons: Reset held 10 s erases saved settings and reboots" $S 'test -e /tmp/rebooted && ts210-config status | grep -c "empty or invalid" | grep -qx 2'
$S 'pkill -f "ts210-buttons /tmp/ev"; pkill -f "sleep 100000"; rm -f /tmp/ev /tmp/rebooted' >/dev/null 2>&1
check "keys: list, refuse to delete the last key, add, delete" $S 'n=$(ts210-config key list | wc -l); ts210-config key add "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIExample k2" && [ $(ts210-config key list | wc -l) = $((n+1)) ] && ts210-config key del $((n+1)) && [ $(ts210-config key list | wc -l) = $n ] && ! ts210-config key add "command=reboot ssh-ed25519 AAAA x"'
check "smb users: add with a password from stdin, list" $S 'echo "S3cret-pw" | ts210-config smb-user add vasya && ts210-config smb-user list | grep -qx vasya'
$S 'ts210-config set SMB_GUEST_SHARES=Public && /usr/libexec/ts210-shares && ksmbd.control -r' >/dev/null 2>&1
sleep 2
check "smb users: guest refused on Movie when guests only get Public" sh -c "! smbclient -N -p 10222 //127.0.0.1/Movie -c ls >/dev/null 2>&1"
check "smb users: vasya reads Movie" sh -c "smbclient -U vasya%S3cret-pw -p 10222 //127.0.0.1/Movie -c ls 2>&1 | grep -q film.mkv"
check "smb users: wrong password refused" sh -c "! smbclient -U vasya%wrong -p 10222 //127.0.0.1/Movie -c ls >/dev/null 2>&1"
check "smb users: saved with the settings and restored by load" $S 'ts210-config save && rm /etc/ksmbd/ksmbdpwd.db && ts210-config load && grep -q "^vasya:" /etc/ksmbd/ksmbdpwd.db'
$S 'ts210-config set SMB_GUEST=0 && /usr/libexec/ts210-shares && ksmbd.control -r' >/dev/null 2>&1; sleep 2
check "smb: with SMB_GUEST=0 no share opens without a password, a user still gets in" sh -c "! smbclient -N -p 10222 //127.0.0.1/Public -c ls >/dev/null 2>&1 && smbclient -U vasya%S3cret-pw -p 10222 //127.0.0.1/Movie -c ls 2>&1 | grep -q film.mkv"
$S 'ts210-config smb-user del vasya; rm -f /etc/ts210.local; /usr/libexec/ts210-shares; ksmbd.control -r; ts210-config reset --yes' >/dev/null 2>&1
check "keys: a deleted key stays revoked after load even if the image has it" $S 'K="ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIRevokedKeyExampleXXXXXXXXXXXXXXXXXXXXXXXX rv"; cp /root/.ssh/authorized_keys /tmp/ak.r && ts210-config key add "$K" && n=$(ts210-config key list | wc -l) && ts210-config key del $n && ts210-config save && echo "$K" >> /root/.ssh/authorized_keys && ts210-config load && ! grep -q RevokedKey /root/.ssh/authorized_keys; rc=$?; cp /tmp/ak.r /root/.ssh/authorized_keys; rm -f /etc/ts210.revoked; ts210-config reset --yes; exit $rc'
check "firewall: LAN_NETS with host bits still loads (normalised)" $S 'FW_NETS="10.0.0.5/8 192.168.1.7/24" /etc/init.d/S80ts210-firewall gen | grep -q "10.0.0.0/8, 192.168.1.0/24" && FW_NETS="10.0.0.5/8 192.168.1.7/24" /etc/init.d/S80ts210-firewall gen | nft -c -f -'
check "firewall: fallback subnet computed on the box (not the default)" $S 'sed "s#^[.] /etc/ts210.conf#. /etc/ts210.conf; FALLBACK_IP=10.20.30.40/16#" /etc/init.d/S80ts210-firewall > /tmp/fw && sh /tmp/fw gen | grep -q "10.20.0.0/16"'
$S 'ts210-config apply net' >/dev/null 2>&1
sleep 3
ssh -O exit -o ControlPath=/tmp/cm-2222 x 2>/dev/null || true
ll_back() { wait_ssh 2222 >/dev/null 2>&1; i=0; while [ $i -lt 20 ]; do $S ip -4 addr show eth0 2>/dev/null | grep -q 'inet 169.254\.' && return 0; sleep 2; i=$((i+1)); done; return 1; }
check "net: after apply net the link-local address comes back" ll_back
dhcp_back() { i=0; while [ $i -lt 30 ]; do $S ip -4 addr show eth0 2>/dev/null | grep -q 'inet 192.168.77.100/' && return 0; sleep 2; i=$((i+1)); done; return 1; }
check "net: after apply net DHCP gets a lease again (firewall loaded)" dhcp_back
check "spindown: service runs" $S 'pgrep -f ts210-spindown >/dev/null || ps | grep -q "[t]s210-spindown"'
# A running SMART self-test does not move the I/O counters: standby would abort it.
$S 'mkdir -p /tmp/fsc; printf "#!/bin/sh\necho \"Self-test execution status: ( 249) Self-test routine in progress...\"\n" > /tmp/fsc/smartctl; chmod +x /tmp/fsc/smartctl; PATH=/tmp/fsc:$PATH /usr/libexec/ts210-spindown 4 1 > /dev/null 2>&1 & echo $! > /tmp/sd.pid; sleep 9; kill $(cat /tmp/sd.pid)' >/dev/null 2>&1
check "spindown: a disk running a SMART self-test is left spinning" $S '! grep -q "spun down" /var/log/messages'
$S '/usr/libexec/ts210-spindown 4 1 > /dev/null 2>&1 & echo $! > /tmp/sd.pid; sleep 9; kill $(cat /tmp/sd.pid)' >/dev/null 2>&1
check "spindown: an idle disk is sent to standby (hdparm -y), once" $S 'grep -q "spun down" /var/log/messages && [ $(grep -c "sda idle.*spun down" /var/log/messages) -le 2 ]'
# Disk overheat: two hot readings in a row -> poweroff. Fake smartctl and poweroff keep the guest up.
$S 'mkdir -p /tmp/fhot; printf "#!/bin/sh\necho \"194 Temperature_Celsius 0x0002 146 146 000 Old_age Always - 61 (Min/Max 20/61)\"\n" > /tmp/fhot/smartctl; printf "#!/bin/sh\necho called >> /tmp/fhot/poweroff.log\n" > /tmp/fhot/poweroff; chmod +x /tmp/fhot/smartctl /tmp/fhot/poweroff; PATH=/tmp/fhot:$PATH timeout 30 /usr/libexec/ts210-spindown 0 1 2 > /dev/null 2>&1; true' >/dev/null 2>&1
check "disk heat: 61 C on two checks -> logged and poweroff called once" $S 'grep -q "sda at 61 C (limit 60 C), check 1 of 2" /var/log/messages && grep -q "sda overheated: powering off" /var/log/messages && [ "$(wc -l < /tmp/fhot/poweroff.log)" = 1 ]'
$S 'printf "#!/bin/sh\necho \"194 Temperature_Celsius 0x0002 146 146 000 Old_age Always - 59 (Min/Max 20/61)\"\n" > /tmp/fhot/smartctl; rm -f /tmp/fhot/poweroff.log; PATH=/tmp/fhot:$PATH timeout 8 /usr/libexec/ts210-spindown 0 1 2 > /dev/null 2>&1; true' >/dev/null 2>&1
check "disk heat: 59 C (under DISK_HOT) -> no poweroff" $S '! test -e /tmp/fhot/poweroff.log'
check "clock: ts210-config time sets the clock and the RTC" $S 'ts210-config time 1800000000 && [ "$(date -u +%Y)" = 2027 ] && hwclock -r | grep -q 2027'
# Power button last: the guest powers off. The disk heat test above already sent one guard (0x69).
n69=$(grep -cx 69 $W/boot.piclog)
pic_send boot 40
check "PIC power button -> status LED red (0x57)" pic_wait boot 57
check "PIC power button -> poweroff guard sent first (0x69)" sh -c "i=0; while [ \$i -lt 30 ]; do [ \$(grep -cx 69 $W/boot.piclog) -gt $n69 ] && exit 0; sleep 1; i=\$((i+1)); done; exit 1"
i=0; while [ $i -lt 60 ] && ! grep -aqE 'reboot: .*(halted|Power down)' $W/boot.log; do sleep 1; i=$((i+1)); done
check "guest halted after power button" grep -aqE 'reboot: .*(halted|Power down)' $W/boot.log
step checks
stop_guest boot 2222
for n in 1 2; do
  if cmp -s d$n.ref d$n.img; then ok "disk $n unchanged after normal boot"; else bad "disk $n changed after normal boot"; changed_sectors d$n.ref d$n.img; fi
done
rm -f d1.ref d2.ref
step "shutdown + disk compare"

# --- 3. Full mode: degraded mirror and no disks, booted in parallel ---
if [ "$MODE" = full ] || [ "$MODE" = boots ]; then   # boots = full without the write tests (verify runs those in parallel)
  fresh g1.img; cp --sparse=always g1.img g1.ref
  qemu degraded 2223 test-initrd.cpio.xz g1.img
  qemu nodisks 2224 test-initrd.cpio.xz
  if wait_ssh 2223; then
    storage_wait 2223
    services_wait 2223 || true
    check "degraded: data mounted" sh -c "$(sshc 2223) grep -q ' /mnt/data ' /proc/mounts"
    rm -rf pulled2; mkdir pulled2
    rsync -a rsync://127.0.0.1:8731/Movie/ pulled2/ >/dev/null 2>&1 || true
    check "degraded: checksums match" sh -c "cd pulled2 && sha256sum -c --quiet ../movie.manifest"
  else bad "degraded: no ssh"; fi
  if wait_ssh 2224; then
    ok "boots and serves ssh with no disks"
    # Overheat poweroff for real, with a short grace: the guest must halt by itself.
    ssh_to 2224 'ts210-config set HOT_SHUTDOWN=5 >/dev/null && killall ts210d' >/dev/null 2>&1 || true
    sleep 3; pic_send nodisks "temp 90"; pic_send nodisks 39
    i=0; while [ $i -lt 90 ] && ! grep -aqE 'reboot: .*(halted|Power down)' $W/nodisks.log; do sleep 1; i=$((i+1)); done
    check "overheat past HOT_SHUTDOWN -> poweroff guard (0x69) sent, guest halted" sh -c "grep -qx 69 $W/nodisks.piclog && grep -aqE 'reboot: .*(halted|Power down)' $W/nodisks.log"
  else bad "no disks: no ssh"; fi
  stop_guest degraded 2223; stop_guest nodisks 2224
  if cmp -s g1.ref g1.img; then ok "disk unchanged after degraded boot"; else bad "disk changed after degraded boot"; changed_sectors g1.ref g1.img; fi
  rm -f g1.ref
  step "degraded + no-disk boots"
fi

[ "$MODE" = boots ] || . /src/tests/qemu/rw-tests.sh
klog_clean
echo "RESULT: $PASS passed, $FAIL failed ($MODE, $(( $(date +%s) - T0 ))s)"
[ $FAIL -eq 0 ]
