# Write mode tests, sourced by run-tests.sh (MODE=rw runs only these, after the disk setup).
# --- Write mode (DISKS_RO=0): own guest, settings as if restored from the flash ---
mkdir -p rwx/etc; cat > rwx/etc/ts210.local <<'EOF'
DISKS_RO=0
SHARES='Movie Music'
SHARES_RW=Movie
WRITE_HOSTS=192.168.77.0/24
NFS=1
SMB_GUEST_SHARES=Movie
EOF
( cd rwx && find . | cpio -o -H newc --quiet ) > rw-extra.cpio
cat test-initrd.cpio.xz rw-extra.cpio > rw-initrd.cpio
fresh w1.img w2.img
halt_guest() { # NAME PORT: clean reboot (rcK runs), wait for QEMU to end, cut power only as a last resort
  pid=$(cat $W/$1.pid); ssh_to $2 'reboot' >/dev/null 2>&1 || true
  i=0; while kill -0 $pid 2>/dev/null && [ $i -lt 90 ]; do sleep 1; i=$((i+1)); done
  if kill -0 $pid 2>/dev/null; then echo "INFO: $1 did not halt in 90 s: power cut"; kill $pid; fi
  wait $pid 2>/dev/null || true; ssh -O exit -o ControlPath=/tmp/cm-$2 x 2>/dev/null || true
}
cut_power() { pid=$(cat $W/$1.pid); kill -9 $pid 2>/dev/null; wait $pid 2>/dev/null || true; ssh -O exit -o ControlPath=/tmp/cm-$2 x 2>/dev/null || true; }
rw_boot() { qemu rw 2225 rw-initrd.cpio w1.img w2.img; wait_ssh 2225 && storage_wait 2225 && services_wait 2225; }
if rw_boot; then
  WS=$(sshc 2225)
  check "rw: adding the bitmap did not start a resync" $WS '! dmesg | grep -q "resync of RAID array"'
  echo "INFO: rw mounts: $($WS grep /mnt/data /proc/mounts | head -1)"
  check "rw: data volume mounted read-write, noatime" sh -c "$WS grep ' /mnt/data ' /proc/mounts | grep ' rw,' | grep -q noatime"
  check "rw: data array read-write, swap array still read-only" sh -c "[ \$($WS grep -c ^md /proc/mdstat) -eq 2 ] && [ \$($WS grep -c read-only /proc/mdstat) -eq 1 ]"
  check "rw: write-intent bitmap added to the data array" $WS 'for m in /sys/block/md*; do [ "$(cat $m/md/array_state)" = readonly ] && continue; mdadm --detail /dev/${m##*/} | grep -q "Intent Bitmap : Internal" && exit 0; done; exit 1'
  check "rw: QTS system partitions 1 and 4 still untouched" $WS 'for p in sda1 sda4 sdb1 sdb4; do set -- $(cat /sys/class/block/$p/stat); [ "$5" = 0 ] || exit 1; done'
  check "rw: SMB guest still cannot write" sh -c "smbclient -N -p 10225 //127.0.0.1/Movie -c 'put /etc/hostname guest.txt' 2>&1 | grep -qE 'NT_STATUS_(ACCESS_DENIED|MEDIA_WRITE_PROTECTED|NETWORK_ACCESS_DENIED)'"
  check "rw: SMB user added (write list rebuilt at once)" $WS 'echo pw-Test1 | ts210-config smb-user add tester >/dev/null && grep -q "write list = tester" /etc/ksmbd/ksmbd.conf'
  head -c 3000000 /dev/urandom > /tmp/rw-smb.bin
  check "rw: SMB user writes to a writable share" smbclient -U tester%pw-Test1 -p 10225 //127.0.0.1/Movie -c 'put /tmp/rw-smb.bin rw-smb.bin'
  rm -f /tmp/rw-smb.back
  smbclient -U tester%pw-Test1 -p 10225 //127.0.0.1/Movie -c 'get rw-smb.bin /tmp/rw-smb.back' >/dev/null 2>&1 || true
  check "rw: SMB write reads back identical" cmp /tmp/rw-smb.bin /tmp/rw-smb.back
  check "rw: written file owned by nobody (65534)" $WS 'ls -ln /mnt/data/Movie/rw-smb.bin | awk "{exit !(\$3 == 65534)}"'
  check "rw: SMB file has no stray exec bit" $WS 'ls -l /mnt/data/Movie/rw-smb.bin | grep -q "^-rw-r.-r.-"'
  check "rw: SMB user cannot write a share not in SHARES_RW" sh -c "smbclient -U tester%pw-Test1 -p 10225 //127.0.0.1/Music -c 'put /etc/hostname x.txt' 2>&1 | grep -qE 'NT_STATUS_(ACCESS_DENIED|MEDIA_WRITE_PROTECTED|NETWORK_ACCESS_DENIED)'"
  check "rw: SMB wrong password refused" sh -c "! smbclient -U tester%wrong -p 10225 //127.0.0.1/Movie -c 'ls' >/dev/null 2>&1"
  check "rw: guest cannot read a password-only share (Music)" sh -c "! smbclient -N -p 10225 //127.0.0.1/Music -c ls >/dev/null 2>&1"
  check "rw: SMB user can read the password-only share" smbclient -U tester%pw-Test1 -p 10225 //127.0.0.1/Music -c ls
  # Per-user limits: bot may only write Movie; viewer may only read Movie and Music.
  DENY='NT_STATUS_(ACCESS_DENIED|MEDIA_WRITE_PROTECTED|NETWORK_ACCESS_DENIED|BAD_NETWORK_NAME)'
  $WS 'echo pw-Bot1 | ts210-config smb-user add bot >/dev/null; echo pw-View1 | ts210-config smb-user add viewer >/dev/null
    ts210-config set "SMB_USER_SHARES=bot=Movie viewer=Movie,Music" SMB_READONLY_USERS=viewer >/dev/null && ts210-config apply >/dev/null'
  check "users: bot writes Movie" smbclient -U bot%pw-Bot1 -p 10225 //127.0.0.1/Movie -c 'put /etc/hostname rw-bot.txt'
  check "users: bot cannot open Music (not in its list)" sh -c "smbclient -U bot%pw-Bot1 -p 10225 //127.0.0.1/Music -c ls 2>&1 | grep -qE '$DENY'"
  check "users: viewer reads Music" smbclient -U viewer%pw-View1 -p 10225 //127.0.0.1/Music -c ls
  check "users: viewer reads Movie" smbclient -U viewer%pw-View1 -p 10225 //127.0.0.1/Movie -c ls
  check "users: viewer cannot write Movie (read-only user)" sh -c "smbclient -U viewer%pw-View1 -p 10225 //127.0.0.1/Movie -c 'put /etc/hostname rw-viewer.txt' 2>&1 | grep -qE '$DENY'"
  check "users: unlimited user still writes Movie and reads Music" sh -c "smbclient -U tester%pw-Test1 -p 10225 //127.0.0.1/Movie -c 'put /etc/hostname rw-t2.txt' >/dev/null && smbclient -U tester%pw-Test1 -p 10225 //127.0.0.1/Music -c ls >/dev/null"
  check "users: guest still reads Movie" smbclient -N -p 10225 //127.0.0.1/Movie -c ls
  check "users: smb-user del works while the user is in a write list" $WS 'ts210-config smb-user del bot >/dev/null 2>&1 && ! grep -q "^bot:" /etc/ksmbd/ksmbdpwd.db && ! grep -qw bot /etc/ksmbd/ksmbd.conf'
  # A deleted name falls back to guest (map to guest = bad user): it may read Movie, never write.
  check "users: deleted user can no longer write" sh -c "smbclient -U bot%pw-Bot1 -p 10225 //127.0.0.1/Movie -c 'put /etc/hostname rw-bot2.txt' 2>&1 | grep -qE '$DENY'"
  $WS 'ts210-config smb-user del viewer >/dev/null; ts210-config unset SMB_USER_SHARES SMB_READONLY_USERS >/dev/null; ts210-config apply >/dev/null'
  check "users: deleted users gone from the password db" $WS '! grep -qE "^(bot|viewer):" /etc/ksmbd/ksmbdpwd.db && grep -q "^tester:" /etc/ksmbd/ksmbdpwd.db'
  check "users: limits gone after unset" $WS '! grep -q "invalid users" /etc/ksmbd/ksmbd.conf && grep -q "write list = tester$" /etc/ksmbd/ksmbd.conf'
  check "rw: rsync offers only guest shares (Movie, not Music)" sh -c "rsync rsync://127.0.0.1:8733/ | grep -q Movie && ! rsync rsync://127.0.0.1:8733/ | grep -q Music && ! rsync rsync://127.0.0.1:8733/Music/ >/dev/null 2>&1"
  check "rw: rsync stays read-only" sh -c "! rsync /etc/hostname rsync://127.0.0.1:8733/Movie/rsync.txt 2>/dev/null"
  # A share that lives on the second volume (Movies2 next to Movies): a tmpfs stands in for data2.
  $WS 'mkdir -p /mnt/data2 && mount -t tmpfs -o size=8m tmpfs /mnt/data2 && mkdir /mnt/data2/Vol2 && chmod 777 /mnt/data2/Vol2 && : > /run/ts210/data2-rw
    . /etc/ts210.conf; echo "$SHARES" > /tmp/sh.bak; echo "$SHARES_RW" > /tmp/shrw.bak
    ts210-config set "SHARES=$SHARES Vol2" "SHARES_RW=$SHARES_RW Vol2" >/dev/null && ts210-config apply >/dev/null'
  check "rw: apply rebuilt the shares at once, Vol2 points at the second volume" $WS 'grep -A1 "^\[Vol2\]" /etc/ksmbd/ksmbd.conf | grep -q "path = /mnt/data2/Vol2"'
  check "rw: SMB user writes to the share on the second volume" smbclient -U tester%pw-Test1 -p 10225 //127.0.0.1/Vol2 -c 'put /etc/hostname v2.txt'
  check "rw: that file landed on the second volume" $WS 'test -s /mnt/data2/Vol2/v2.txt && ! test -e /mnt/data/Vol2'
  $WS 'ts210-config set "SHARES=$(cat /tmp/sh.bak)" "SHARES_RW=$(cat /tmp/shrw.bak)" >/dev/null && rm -f /run/ts210/data2-rw && umount /mnt/data2 && ts210-config apply >/dev/null'
  check "rw: share gone again after SHARES restored" $WS '! grep -q "^\[Vol2\]" /etc/ksmbd/ksmbd.conf'
  mkdir -p /mnt/nfsw; umount /mnt/nfsw 2>/dev/null || true
  # nfsd starts after the volume is mounted; under load (parallel suites) that can take a while.
  nfs_mount() { i=0; while [ $i -lt 30 ]; do timeout 20 mount -t nfs4 -o port=11225,proto=tcp 127.0.0.1:/ /mnt/nfsw 2>/tmp/nfsw.err && return 0; sleep 2; i=$((i+1)); done; echo "INFO: nfs mount: $(cat /tmp/nfsw.err)"; return 1; }
  check "rw: NFS mount" nfs_mount
  check "nfs: grace period cut to 10 s" $WS 'test "$(cat /proc/fs/nfsd/nfsv4gracetime)" = 10 && dmesg | grep -q "starting 10-second grace"'
  # The first OPEN after nfsd start used to stall for the whole 90 s grace period.
  check "nfs: file read over NFS matches checksum (no grace stall)" timeout 60 sh -c "cd /mnt/nfsw/Movie && grep -v 'rw-' $W/movie.manifest | sha256sum -c --quiet"
  check "nfs: only shared folders visible (no Priv)" sh -c "ls /mnt/nfsw | grep -q Movie && ! ls -a /mnt/nfsw | grep -qE 'Priv|qpkg|Soft'"
  head -c 2000000 /dev/urandom > /tmp/rw-nfs.bin
  check "rw: NFS write to the writable share" timeout 60 cp /tmp/rw-nfs.bin /mnt/nfsw/Movie/rw-nfs.bin
  check "rw: NFS cannot write a share not in SHARES_RW" sh -c "! timeout 30 cp /etc/hostname /mnt/nfsw/Music/x.txt 2>/dev/null"
  umount /mnt/nfsw 2>/dev/null || true
  check "rw: NFS file on the volume, owned by nobody" $WS 'ls -ln /mnt/data/Movie/rw-nfs.bin | awk "{exit !(\$3 == 65534 && \$5 == 2000000)}"'
  NFSSUM=$(sha256sum < /tmp/rw-nfs.bin | cut -c1-64)
  # Idle volume must not write by itself (ext4 timers, lazy init, md): else the disks never sleep.
  # After writes md clears its bitmap bits lazily (a few 5 s daemon rounds): wait for that first.
  check "rw: bitmap clean again shortly after the writes" $WS 'sync; i=0; while [ $i -lt 45 ]; do mdadm -X /dev/sda3 2>/dev/null | grep -q " 0 dirty" && exit 0; sleep 2; i=$((i+1)); done; exit 1'
  $WS 'sleep 10' >/dev/null 2>&1
  check "rw: idle for 40 s -> no writes to the disks (they can sleep)" $WS 'a=$(awk "{print \$5}" /sys/block/sda/stat); sleep 40; [ "$(awk "{print \$5}" /sys/block/sda/stat)" = "$a" ]'
  step "rw: writes"
  halt_guest rw 2225
  # md metadata 1.0 sits at the end: the filesystem starts at the start of partition 3.
  for n in 1 2; do
    set -- $(sfdisk -d w$n.img | awk -F'[=,]' '/img3 /{gsub(/ /,""); print $2, $4}')
    dd if=w$n.img of=w$n.p3 bs=512 skip=$1 count=$2 2>/dev/null
    check "rw: clean shutdown -> disk $n: filesystem clean, e2fsck finds nothing" sh -c "dumpe2fs -h w$n.p3 2>/dev/null | grep -qE '^Filesystem state: +clean\$' && e2fsck -fn w$n.p3 >/dev/null 2>&1"
  done
  rm -f w1.p3 w2.p3
  step "rw: clean shutdown"
  # Second boot: everything still there, no resync after a clean stop; then a power cut mid-write.
  if rw_boot; then
      check "rw: after reboot both files still there and intact" $WS "[ \"\$(wc -c < /mnt/data/Movie/rw-smb.bin)\" = 3000000 ] && [ \"\$(sha256sum < /mnt/data/Movie/rw-nfs.bin | cut -c1-64)\" = $NFSSUM ]"
    check "rw: no resync after a clean shutdown" $WS '! grep -qE "resync|recovery" /proc/mdstat'
    check "rw: settings kept the volume writable" sh -c "$WS grep ' /mnt/data ' /proc/mounts | grep -q ' rw,'"
    $WS 'nohup dd if=/dev/urandom of=/mnt/data/Movie/cut.bin bs=64k count=4000 > /dev/null 2>&1 < /dev/null &' >/dev/null 2>&1
    sleep 6
    check "rw: data being written when power is cut" $WS 'test -s /mnt/data/Movie/cut.bin'
    cut_power rw 2225
    step "rw: power cut"
    if rw_boot; then
      echo "INFO: rw after cut: $($WS 'dmesg | grep -E "md12|bitmap|EXT4"' | tr '\n' '|')"
      check "rw: after the power cut: boots, volume mounted read-write again" sh -c "$WS grep ' /mnt/data ' /proc/mounts | grep -q ' rw,'"
      check "rw: after the power cut: earlier files intact" $WS "[ \"\$(sha256sum < /mnt/data/Movie/rw-nfs.bin | cut -c1-64)\" = $NFSSUM ]"
      # The bitmap limits the resync to what was being written: it must be over in seconds.
      resync_done() { i=0; while [ $i -lt 60 ]; do $WS '! grep -qE "resync|recovery" /proc/mdstat' && return 0; sleep 2; i=$((i+1)); done; return 1; }
      check "rw: after the power cut: mirror back in sync within 2 minutes (bitmap)" resync_done
      check "rw: after the power cut: both halves active [UU]" $WS 'grep -c "\[UU\]" /proc/mdstat | grep -qx 2'
      check "rw: after the power cut: alert-free journal recovery logged" $WS 'dmesg | grep -qiE "recovery complete|mounted filesystem.*r/w"'
      halt_guest rw 2225
      step "rw: after power cut"
    else bad "rw: no boot after the power cut"; tail -40 rw.log; fi
  else bad "rw: second boot failed"; tail -40 rw.log; fi
else bad "rw: guest did not come up"; tail -40 rw.log; fi
# Writes on, but one disk missing (not spun up in time, dead): served read-only, alert raised,
# so the two halves can never drift apart.
fresh w1.img
qemu rwdeg 2226 rw-initrd.cpio w1.img
if wait_ssh 2226 && storage_wait 2226; then
  DS=$(sshc 2226)
  check "rw degraded: data served read-only" sh -c "$DS grep ' /mnt/data ' /proc/mounts | grep -q ' ro,'"
  check "rw degraded: array not switched to read-write, no data-rw marker" sh -c "$DS grep -q read-only /proc/mdstat && ! $DS test -f /run/ts210/data-rw"
  check "rw degraded: alert raised" $DS 'grep -q "degraded: data served READ-ONLY" /var/log/messages'
  cut_power rwdeg 2226
else bad "rw degraded: no boot"; tail -30 rwdeg.log; cut_power rwdeg 2226; fi
