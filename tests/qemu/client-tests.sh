#!/bin/bash
# Real Linux cifs client (the kernel of the Docker VM) against the TS-210 image in QEMU.
# Mutations for checking the test itself: MUT=nocap (ksmbd defaults), MUT=1m; ONLY="mem update" picks phases.
set -u
W=${QEMU_WORK:-/work/qemu-client}; BD=/work/qemu-base; IMG=${IMG:-/work/output-next/images}; K=/work/images
O=/src/build/br2-external/board/ts210/overlay
mkdir -p $W; cd $W; rm -f -- *.log
PASS=0; FAIL=0; T0=$(date +%s); TS=$T0
ok()   { PASS=$((PASS+1)); echo "PASS: $*"; }
bad()  { FAIL=$((FAIL+1)); echo "FAIL: $*"; [ ! -s diag ] || { cat diag; rm -f diag; }; }
check(){ d=$1; shift; if "$@" >/dev/null 2>&1; then ok "$d"; else bad "$d"; fi; }
step() { now=$(date +%s); echo "TIME: $1 $((now-TS))s (total $((now-T0))s)"; TS=$now; }
NAS=192.168.77.2; PI=192.168.77.20

# --- network: bridge with the guest's tap and a "Pi" in its own namespace -------------------
ip link add br0 type bridge; ip addr add 192.168.77.1/24 dev br0; ip link set br0 up
ip tuntap add dev tap0 mode tap; ip link set tap0 master br0 up
ip netns add pi; ip link add vpi type veth peer name eth0 netns pi; ip link set vpi master br0 up
nsenter --net=/run/netns/pi sh -c "ip addr add $PI/24 dev eth0; ip link set eth0 up; ip link set lo up"
pi() { nsenter --net=/run/netns/pi "$@"; }
sysctl -qw net.ipv4.tcp_syn_retries=2 2>/dev/null

ssh-keygen -q -t ed25519 -N "" -f /tmp/ckey </dev/null
S="ssh -i /tmp/ckey -o UserKnownHostsFile=/dev/null -o StrictHostKeyChecking=no -o LogLevel=ERROR -o BatchMode=yes -o ConnectTimeout=5 -o ServerAliveInterval=3 -o ServerAliveCountMax=5 -o ControlMaster=auto -o ControlPath=/tmp/ccm -o ControlPersist=300 root@$NAS"

initrd() { # OUT MUTATION: shipped image + typical settings
  d=$(mktemp -d); mkdir -p $d/root/.ssh $d/etc $d/usr/libexec; chmod 755 $d   # its mode becomes the mode of / in the guest
  cp /tmp/ckey.pub $d/root/.ssh/authorized_keys; chmod 700 $d/root $d/root/.ssh; chmod 600 $d/root/.ssh/authorized_keys
  cat > $d/etc/ts210.local <<'C'
IP=192.168.77.50/24
DISKS_RO=0
SHARES='Movie Music'
SHARES_RW='Movie Music'
SMB_GUEST=0
RSYNC=0
SMB_USER_SHARES='pi=Movie viewer=Movie,Music'
SMB_READONLY_USERS=viewer
C
  [ ! -s /tmp/pwd.db ] || { mkdir -p $d/etc/ksmbd; cp /tmp/pwd.db $d/etc/ksmbd/ksmbdpwd.db; chmod 600 $d/etc/ksmbd/ksmbdpwd.db; }   # as restored from RootFS2
  if [ -n "$2" ]; then cp $O/usr/libexec/ts210-shares $d/usr/libexec/
    case $2 in nocap) sed -i '/smb2 max/d' $d/usr/libexec/ts210-shares ;; 1m) sed -i 's/ = 4M/ = 1M/' $d/usr/libexec/ts210-shares ;; esac; fi
  ( cd $d && find . | cpio -o -H newc -R 0:0 --quiet ) > x.cpio
  cat $IMG/rootfs.cpio.xz $K/qemu-modules.cpio.xz x.cpio > $1; rm -rf $d
}
boot() { # INITRD
  BOOTN=$((BOOTN+1)); rm -f mon; QEMU_AUDIO_DRV=none qemu-system-arm -M versatilepb -cpu arm926 -m 256 -nographic -no-reboot \
    -kernel $K/qemu-zImage -dtb $K/qemu-versatile-pb.dtb -initrd $1 \
    -append "console=ttyAMA0 mtdparts=\"mtdram test device:2048k(Kernel),9216k(RootFS1),3072k(RootFS2)\"" \
    -device ich9-ahci,id=ahci -drive file=c1.img,if=none,format=raw,id=a -device ide-hd,drive=a,bus=ahci.0 \
    -drive file=c2.img,if=none,format=raw,id=b -device ide-hd,drive=b,bus=ahci.1 \
    -device virtio-rng-pci -rtc base=2026-12-18T12:00:00 -monitor unix:mon,server,nowait -serial file:console-$BOOTN.log \
    -netdev tap,id=n0,ifname=tap0,script=no,downscript=no -device virtio-net-pci,netdev=n0,romfile= > qemu.log 2>&1 &
  QP=$!; ssh -O exit -o ControlPath=/tmp/ccm x 2>/dev/null
  i=0; while [ $i -lt 90 ]; do $S test -f /run/ts210/storage-done 2>/dev/null && smb_up && return 0; sleep 1; i=$((i+1)); done; return 1
}
BOOTN=0
trap finish EXIT INT TERM
smb_up() { timeout 3 bash -c "echo > /dev/tcp/$NAS/445" 2>/dev/null; }
hmp() { python3 - mon "$@" <<'PY'
import socket,sys
s=socket.socket(socket.AF_UNIX); s.settimeout(20)
try: s.connect(sys.argv[1])
except OSError: sys.exit(1)
def wait():
    b=b""
    while not b.endswith(b"(qemu) "): b+=s.recv(65536)
wait()
for c in sys.argv[2:]: s.sendall((c+"\n").encode()); wait()
PY
}
diskw() { hmp "block_set_io_throttle a 0 0 $1 0 0 0" "block_set_io_throttle b 0 0 $1 0 0 0"; }
M=/mnt/pi; mkdir -p $M
mnt() { pi mount -i -t cifs //$NAS/Movie $M -o ip=$NAS,username=pi,password=pw-Pi1,vers=3.1.1,soft,echo_interval=${ECHO:-10}; }
# streams PREFIX N MB: N parallel writers; the client's exit codes are kept but not trusted
streams() { p=$1 n=$2 mb=$3; pids=; for i in $(seq $n); do ( timeout ${WT:-90} dd if=/tmp/src bs=1M count=$mb skip=$i of=$M/$p$i conv=fsync 2>/dev/null; echo $? > rc-$p$i ) & pids="$pids $!"; done; }
# same data on the NAS itself, read on the server (not through the client)
one() { # PREFIX I MB: the file read on the server equals what the client was given
  a=$(dd if=/tmp/src bs=1M count=$3 skip=$2 2>/dev/null | md5sum | cut -c1-32); b=$($S "md5sum /mnt/data/Movie/$1$2" 2>/dev/null | cut -c1-32)
  [ "$a" = "$b" ] || { echo "INFO: $1$2 differs, client rc=$(cat rc-$1$2 2>/dev/null), size on NAS $($S "wc -c < /mnt/data/Movie/$1$2" 2>&1 | tail -1)" >> diag; return 1; }; }
sums() { $S sync; e=0; for i in $(seq $2); do one $1 $i $3 || e=1; done; return $e; }
KBAD='oom-kill|Out of memory|page allocation failure|vmalloc error|WARNING:|BUG:|Oops|Kernel panic|blocked for more|NETDEV WATCHDOG|EXT4-fs error|I/O error|soft lockup'
kclean() { [ -s console-$BOOTN.log ] && ! grep -aqE "$KBAD" console-$BOOTN.log; }
kshow() { grep -aE "$KBAD" console-$BOOTN.log | cut -c1-140 | sort | uniq -c | sort -rn | head -6 | sed 's/^/INFO: /'; }
lowmem() { $S "awk '{for(i=1;i<=NF;i++) if(\$i ~ /^memfree=/){v=substr(\$i,9)+0; if(m==\"\"||v<m)m=v}} END{print m}' /run/ts210/statlog"; }
# The cifs client lives in the Docker VM's kernel: if the guest dies, writers hang in D state, survive
# kill -9 and keep the container alive for ever. Only a server at the same address lets them finish.
alive() { kill -0 $QP 2>/dev/null && ! grep -aq "Kernel panic" console-$BOOTN.log; }
revive() { alive && return 0; echo "INFO: guest dead: $(grep -a "Kernel panic" console-$BOOTN.log | head -1)"; kill -9 $QP 2>/dev/null; wait $QP 2>/dev/null; boot i0 || true; }
drain() { while [ -n "$(jobs -rp | grep -vx "$QP")" ]; do alive || { DIED=1; revive; }; sleep 1; done; }   # instead of a bare wait
DIED=
finish() { trap - EXIT; kill $BG 2>/dev/null; revive; drain; timeout 10 umount -f -l $M 2>/dev/null; kill -9 $QP 2>/dev/null; echo "RESULT: $PASS passed, $FAIL failed (clients, $(( $(date +%s) - T0 ))s)"; [ $FAIL -eq 0 ]; exit; }
BG=; BMB=${BMB:-38}   # 6 x 38 MB fits the test volume (about 250 MB free)

head -c 420M /dev/urandom > /tmp/src
B=$(ls -t $BD/base-*.d1 | head -1); cp --sparse=always $B c1.img; cp --sparse=always ${B%.d1}.d2 c2.img
initrd i1 "${MUT1:-${MUT:-}}"
if boot i1; then ok "boot with typical settings"; check "first boot: the NAS made its own SSH host key (none in the image)" $S '[ -s /etc/dropbear/dropbear_ed25519_host_key ] && grep -q "new host key made" /var/log/messages'; else bad "no boot"; tail -20 console-1.log; finish; fi
$S 'echo pw-Pi1 | ts210-config smb-user add pi >/dev/null; echo pw-V1 | ts210-config smb-user add viewer >/dev/null'
$S 'cat /etc/ksmbd/ksmbdpwd.db' > /tmp/pwd.db; initrd i2 "${MUT2:-}"; initrd i0 ""
mnt_retry() { i=0; while [ $i -lt 10 ]; do mnt && return 0; i=$((i+1)); sleep 1; done; return 1; }
check "cifs mount from a real Linux kernel" mnt_retry; echo "INFO: mount attempts failed: $i"
[ -d $M ] && grep -q " $M cifs" /proc/mounts || { dmesg | tail -4; finish; }
echo "INFO: client: $(grep " $M " /proc/mounts | grep -oE "wsize=[0-9]+|vers=[0-9.]+" | tr '\n' ' ')"
# Older clients (6.12.60 has no cifs_renegotiate_iosize, 6.16 has) keep the size they negotiated for the life of the mount: a smaller limit
# in a new image breaks their writes (2026-12-21). The Docker client renegotiates, so check the size itself.
check "limits: the server still offers 4 MB reads and writes" sh -c "grep ' $M ' /proc/mounts | grep 'rsize=4194304' | grep -q 'wsize=4194304'"
step "boot + mount"

# 1. Full speed first (the client collects credits), then the disk nearly stops: what is in flight
#    must stay bounded. ksmbd's defaults (8192 credits) kill the guest here.
if [[ " ${ONLY:-mem restart vanish jitter update} " == *" mem "* ]]; then
diskw ${DW:-6000000}; streams b 6 $BMB; sleep ${STALL:-20}; diskw 0; drain
[ -z "$DIED" ] && kclean && ok "mem: no OOM, no failed allocation in the kernel log" || { bad "mem: no OOM, no failed allocation in the kernel log"; kshow; }
if [ -z "$DIED" ] && $S true 2>/dev/null; then ok "mem: NAS alive after a stalled disk under 6 full-speed streams"; echo "INFO: lowest memfree $(lowmem) MB"
else bad "mem: NAS dead after a stalled disk under 6 full-speed streams"; kshow; step mem; finish; fi
check "mem: all 6 files complete on the NAS itself" sums b 6 $BMB
$S 'rm -f /mnt/data/Movie/b*'; step "mem: streams + stalled disk"
fi
# 2. Server restart under a live mount, writes going on.
if [[ " ${ONLY:-mem restart vanish jitter update} " == *" restart "* ]]; then
streams r 2 60; sleep 1; $S 'ksmbd.control -s; sleep 1; killall ksmbd.mountd' >/dev/null 2>&1; drain
echo "INFO: writers interrupted by the restart ended with rc $(cat rc-r1) $(cat rc-r2) (EIO is allowed, silent loss is not)"
i=0; while [ $i -lt 40 ] && ! smb_up; do sleep 1; i=$((i+1)); done
for i in 1 2; do [ "$(cat rc-r$i)" = 0 ] && check "restart: file $i reported as written is on the NAS" one r $i 60; done
streams s 2 30; drain; check "restart: the old mount writes again, data on the NAS" sums s 2 30
$S 'rm -f /mnt/data/Movie/[rs][12]'; step restart
fi
# 3. The client vanishes in the middle of a write.
if [[ " ${ONLY:-mem restart vanish jitter update} " == *" vanish "* ]]; then
f0=$($S "awk '/MemAvailable/{print int(\$2/1024)}' /proc/meminfo")
streams v 3 60; sleep 1; ip link set vpi down
sleep 3; check "vanish: another client is served meanwhile" timeout 10 smbclient -U viewer%pw-V1 //$NAS/Movie -c 'get film.mkv /tmp/v.mkv'
check "vanish: what it read is right" sh -c "[ \$(md5sum < /tmp/v.mkv | cut -c1-32) = $($S 'md5sum /mnt/data/Movie/film.mkv' | cut -c1-32) ]"
sleep ${VAN:-6}; ip link set vpi up; drain
echo "INFO: MemAvailable before $f0 MB, after $($S "awk '/MemAvailable/{print int(\$2/1024)}' /proc/meminfo") MB; client rc $(cat rc-v1 rc-v2 rc-v3 | tr '\n' ' ')"
streams w 1 20; drain; check "vanish: back again, the same mount writes, data on the NAS" sums w 1 20
$S 'rm -f /mnt/data/Movie/[vw]?'; step vanish
fi
# 4. Bad Wi-Fi.
if [[ " ${ONLY:-mem restart vanish jitter update} " == *" jitter "* ]]; then
pi tc qdisc add dev eth0 root netem delay 8ms 6ms 25% loss 0.5% rate 200mbit limit 4000; tc qdisc add dev vpi root netem delay 4ms 4ms loss 0.2% limit 4000
s=$(date +%s); streams j 3 20; drain; echo "INFO: jitter: 60 MB in $(( $(date +%s) - s )) s"
check "jitter: data on the NAS" sums j 3 20
pi tc qdisc del dev eth0 root; tc qdisc del dev vpi root; $S 'rm -f /mnt/data/Movie/j?'; step jitter
fi
# 5. Update under load, then the NEXT image comes up under the same mount.
if [[ " ${ONLY:-mem restart vanish jitter update} " == *" update "* ]]; then
$S 'mkdir -p /tmp/upd'; for f in uImage mtd2-rootfs.bin SHA256SUMS; do $S "cat > /tmp/upd/$f" < $IMG/$f; done
$S 'cat > /tmp/mtdcmp; chmod +x /tmp/mtdcmp' < /src/tests/qemu/guest/mtdcmp
# The real SPI flash takes minutes, mtdram no time at all: stretch each write to SLOW seconds.
$S "mkdir -p /tmp/slow; printf '#!/bin/sh\nsleep ${SLOW:-8}\nexec /usr/sbin/flashcp \"\$@\"\n' > /tmp/slow/flashcp; chmod +x /tmp/slow/flashcp; tail -n 2 /tmp/slow/flashcp" >/dev/null
diskw 6000000; streams l 6 $BMB; sleep 3   # the same load that kills an unbounded ksmbd
check "update: ts210-update finishes while a client writes at full speed" $S 'PATH=/tmp/slow:$PATH ts210-update /tmp/upd'
check "update: flash holds the new image" $S '/tmp/mtdcmp Kernel /tmp/upd/uImage && /tmp/mtdcmp RootFS1 /tmp/upd/mtd2-rootfs.bin'
echo "INFO: lowest memfree $(lowmem) MB"; kclean && ok "kernel log clean (boot 1)" || { bad "kernel log clean (boot 1)"; kshow; }
diskw 0; $S 'rm -rf /tmp/upd; reboot' >/dev/null 2>&1; i=0; while kill -0 $QP 2>/dev/null && [ $i -lt 30 ]; do sleep 1; i=$((i+1)); done
kill $QP 2>/dev/null; wait $QP 2>/dev/null; step "update under load"
rm -f rc-l*; if boot i2; then drain; $S 'rm -f /mnt/data/Movie/l?'; ok "next image boots"; else bad "next image does not boot"; finish; fi
i=0; while [ $i -lt 40 ] && ! timeout 5 ls $M >/dev/null 2>&1; do sleep 1; i=$((i+1)); done
echo "INFO: client after the reboot: $(grep " $M " /proc/mounts | grep -oE "wsize=[0-9]+")"
streams u 3 25; drain; check "upgrade: the mount from before the update writes on, data on the NAS" sums u 3 25
$S 'rm -f /mnt/data/Movie/[lu]?'; step "next image under the old mount"
fi
kclean && ok "kernel log clean (last boot)" || { bad "kernel log clean (last boot)"; kshow; }
finish
