#!/bin/sh
# Runs after every target assembly (also on incremental rebuilds): must be idempotent.
set -eu
T="$TARGET_DIR"

# Package init scripts this system must not run (our own scripts and inittab cover them):
#   S35nftables would load a firewall at every boot; S30rpcbind/S60nfs would start NFSv3,
#   rpcbind, statd and a second mountd regardless of NFS= in /etc/ts210.conf.
#   S50mdnsd would start a second mdnsd without our settings (it announced the fallback address).
for f in S35nftables S50crond S11modules S50dropbear S30rpcbind S60nfs S50mdnsd; do
  rm -f "$T/etc/init.d/$f"
done
# Prune what dependencies drag in but this NAS never runs (flash space: RootFS1 is 9 MiB).
#   lvm2/libaio/device-mapper: nfs-utils NFSv4 pulls them only for pNFS block layouts (blkmapd).
#   sqlite/libevent/keyutils: nfsdcld, fsidd, rpc.idmapd, nfsidmap. Server runs sec=sys with
#     numeric ids (nfsd default nfs4_disable_idmapping=1) and NO client tracking (nfsdcld gone,
#     NFSD_LEGACY_CLIENT_TRACKING off): no lock reclaim after a NAS reboot, hence the 10 s grace.
#   NFSv3 helpers (rpcbind, statd): we serve NFSv4 only (rpc.nfsd -N 3).
#   glib beyond libglib: ksmbd.tools links libglib only. libnl: only libnl-3 and libnl-genl.
#   mtd-utils: only flashcp/flash_erase/mtdinfo/flash_lock/flash_unlock are used.
#   e2fsprogs extras and dev tools nobody calls on a NAS.
prune() { for g in "$@"; do for f in $T/$g; do [ -e "$f" ] || [ -L "$f" ] || continue; rm -rf "$f"; done; done; }
prune 'usr/sbin/lv*' 'usr/sbin/pv*' 'usr/sbin/vg*' usr/sbin/dmeventd usr/sbin/blkdeactivate \
  'usr/sbin/lvm*' 'sbin/lvm*' usr/sbin/dmsetup usr/sbin/dmstats usr/sbin/blkmapd usr/sbin/fsadm \
  'usr/lib/liblvm2*' 'usr/lib/libdevmapper*' usr/lib/device-mapper 'usr/lib/libaio*' etc/lvm \
  usr/bin/sqlite3 'usr/lib/libsqlite3*' usr/sbin/fsidd 'usr/sbin/nfsdcl*' \
  'usr/lib/libevent*' usr/sbin/rpc.idmapd usr/sbin/nfsidmap 'usr/lib/libnfsidmap*' \
  bin/keyctl sbin/request-key sbin/key.dns_resolver 'usr/lib/libkeyutils*' etc/request-key.d etc/request-key.conf \
  usr/sbin/rpcbind usr/bin/rpcinfo usr/sbin/rpc.statd usr/sbin/sm-notify usr/sbin/start-statd \
  usr/sbin/rpcctl usr/sbin/mountstats usr/sbin/nfsstat usr/libexec/nfsrahead 'usr/lib/udev' \
  usr/bin/gapplication usr/bin/gdbus 'usr/bin/gi-*' usr/bin/gio usr/bin/gio-querymodules usr/bin/gresource \
  usr/bin/gsettings usr/libexec/gio-launch-desktop usr/lib/gio usr/share/glib-2.0 \
  'usr/lib/libgio-2.0*' 'usr/lib/libgobject-2.0*' 'usr/lib/libgmodule-2.0*' 'usr/lib/libgthread-2.0*' \
  'usr/lib/libgirepository-2.0*' 'usr/lib/libffi*' 'usr/lib/libpcre2-posix*' usr/bin/pcre2grep usr/bin/pcre2test \
  'usr/lib/libnl-route-3*' 'usr/lib/libnl-nf-3*' 'usr/lib/libnl-idiag-3*' 'usr/lib/libnl-xfrm-3*' \
  'usr/sbin/ubi*' 'usr/sbin/nand*' usr/sbin/mtd_debug \
  bin/chattr bin/lsattr sbin/e4crypt sbin/e2freefrag sbin/filefrag sbin/e2undo sbin/e2mmpstatus \
  bin/compile_et bin/mk_cmds 'usr/lib/libss*' usr/share/et usr/share/ss \
  'usr/lib/*-gdb.py'

# Long-running services under init with respawn, regenerated on every build.
# Target dir is reused between builds: files removed from the overlay stay unless deleted here.
for f in etc/init.d/S70ts210-disks etc/init.d/S05ts210-clock etc/init.d/S60ts210-rsyncd etc/init.d/S90ts210-pic etc/nftables.conf etc/rsyncd.conf; do
  rm -f "$T/$f"
done
IT="$T/etc/inittab"
# Drop all non-console respawn lines and our markers (any generation), then insert the current set.
sed -i -e '/^::respawn:/d' -e '/# ts210-respawn/d' "$IT"
sed -i '/^::shutdown:\/etc\/init.d\/rcK/i\
# ts210-respawn begin\
::respawn:/usr/libexec/ts210-svc dropbear\
::respawn:/usr/libexec/ts210-svc watchdog\
::respawn:/usr/libexec/ts210-svc ts210d\
::respawn:/usr/libexec/ts210-svc rsyncd\
::respawn:/usr/libexec/ts210-svc ksmbd\
::respawn:/usr/libexec/ts210-svc mountd\
::respawn:/usr/libexec/ts210-svc mdmon\
::respawn:/usr/libexec/ts210-svc smartd\
::respawn:/usr/libexec/ts210-svc ntpd\
::respawn:/usr/libexec/ts210-svc idle\
::respawn:/usr/libexec/ts210-svc zcip\
::respawn:/usr/libexec/ts210-svc mdnsd\
::respawn:/usr/libexec/ts210-svc buttons\
::respawn:/usr/libexec/ts210-svc link\
::respawn:/usr/libexec/ts210-svc spindown\
::respawn:/usr/libexec/ts210-svc statlog\
# ts210-respawn end
' "$IT"

# RAM-backed dirs with hard caps (idempotent: options rewritten, not appended).
sed -i -E 's#^(tmpfs[[:space:]]+/tmp[[:space:]]+tmpfs[[:space:]]+)[^[:space:]]+#\1mode=1777,size=32m#; s#^(tmpfs[[:space:]]+/run[[:space:]]+tmpfs[[:space:]]+)[^[:space:]]+#\1mode=0755,nosuid,nodev,size=8m#' "$T/etc/fstab"

# Security: no password for root (SSH is key-only; no empty-password su/console login),
# no setuid busybox, /dev/shm capped and noexec.
sed -i -E 's#^root:[^:]*:#root:*:#' "$T/etc/shadow"
# Key pairing user (ts210-pair): no password (locked) except while pairing mode is open.
grep -q '^pair:' "$T/etc/passwd" || echo 'pair:x:1100:1100:key pairing:/run/ts210-pair:/bin/sh' >> "$T/etc/passwd"
grep -q '^pair:' "$T/etc/group" || echo 'pair:x:1100:' >> "$T/etc/group"
grep -q '^pair:' "$T/etc/shadow" || echo 'pair:*:20000:0:99999:7:::' >> "$T/etc/shadow"
grep -qx /bin/sh "$T/etc/shells" 2>/dev/null || echo /bin/sh >> "$T/etc/shells"
chmod u-s "$T/bin/busybox"
# A real directory (Buildroot makes it a link into /run) with no host key: each NAS makes its own.
rm -rf "$T/etc/dropbear"; mkdir -m 700 "$T/etc/dropbear"
rm -rf "$T/root/.ssh"; mkdir -m 700 "$T/root/.ssh"; chmod 700 "$T/root"
sed -i -E 's#^(tmpfs[[:space:]]+/dev/shm[[:space:]]+tmpfs[[:space:]]+)[^[:space:]]+#\1mode=1777,size=4m,nosuid,nodev,noexec#; s#^(tmpfs[[:space:]]+/tmp[[:space:]]+tmpfs[[:space:]]+)[^[:space:]]+#\1mode=1777,size=32m,nosuid,nodev#' "$T/etc/fstab"

# Every remaining ELF must find all its NEEDED libraries inside the image: catches a prune
# above (or a package change) that removes a library something still links against.
RE=$(ls "$HOST_DIR"/bin/*-readelf 2>/dev/null | head -1)
[ -x "$RE" ] || { echo "post-build: no readelf in $HOST_DIR/bin: cannot check libraries" >&2; exit 1; }
missing=0; checked=0
find "$T" -type f \( -perm -u+x -o -name '*.so*' \) ! -path "$T/lib/modules/*" > "$BUILD_DIR/ts210-elf.list"
while IFS= read -r f; do
  "$RE" -h "$f" >/dev/null 2>&1 || continue
  checked=$((checked + 1))
  for n in $("$RE" -d "$f" 2>/dev/null | sed -n 's/.*(NEEDED).*\[\(.*\)\]/\1/p'); do
    [ -e "$T/lib/$n" ] || [ -e "$T/usr/lib/$n" ] || { echo "post-build: ${f#$T/} needs missing $n" >&2; missing=1; }
  done
done < "$BUILD_DIR/ts210-elf.list"
[ "$checked" -ge 50 ] || { echo "post-build: only $checked ELF files checked: the check itself is broken" >&2; exit 1; }
[ "$missing" = 0 ] || { echo "post-build: unresolved libraries, refusing to build" >&2; exit 1; }
# Links into removed files (exec of a pruned helper fails only at runtime otherwise).
# Resolve absolute links inside the target, not on the build host.
in_target() { # PATH inside the target -> that path on the build host, one link level resolved in the target
  if [ -L "$T/$1" ]; then d=$(readlink "$T/$1"); case "$d" in /*) echo "$T$d" ;; *) echo "$(dirname "$T/$1")/$d" ;; esac
  else echo "$T/$1"; fi
}
for l in $(find "$T/bin" "$T/sbin" "$T/usr/bin" "$T/usr/sbin" "$T/usr/libexec" "$T/lib" "$T/usr/lib" -type l); do
  [ -e "$(in_target "${l#$T/}")" ] || { echo "post-build: dangling link ${l#$T/} -> $(readlink "$l")" >&2; missing=1; }
done
# Everything the overlay scripts and services call must be there.
for b in bin/busybox sbin/mdadm sbin/mdmon sbin/mke2fs sbin/e2fsck sbin/tune2fs sbin/badblocks sbin/hdparm \
  usr/sbin/flashcp usr/sbin/flash_erase usr/sbin/mtdinfo usr/sbin/exportfs usr/sbin/rpc.nfsd usr/sbin/rpc.mountd \
  usr/sbin/ksmbd.mountd usr/sbin/ksmbd.control usr/sbin/smartd usr/sbin/smartctl usr/sbin/nft usr/sbin/ethtool \
  usr/sbin/dropbear usr/bin/dropbearkey usr/libexec/ts210-mac usr/bin/rsync usr/sbin/ts210d usr/sbin/ts210-update usr/sbin/ts210-split usr/sbin/ts210-config usr/sbin/mdnsd usr/sbin/ksmbd.adduser \
  usr/libexec/ts210-pair usr/libexec/ts210-pair-take usr/libexec/ts210-buttons usr/libexec/ts210-zcip usr/libexec/ts210-dhcp usr/libexec/ts210-spindown; do
  [ -x "$(in_target "$b")" ] || { echo "post-build: required $b missing" >&2; missing=1; }
done
# Nothing but known init scripts may start services (a package script = a second daemon).
for f in "$T"/etc/init.d/S*; do
  case "${f##*/}" in
  S0[0-9]ts210-*|S[1-9][0-9]ts210-*|S01syslogd|S02klogd|S02sysctl|S10mdev|S01seedrng|S20seedrng|S20urandom|S40network) ;;
  *) echo "post-build: unexpected init script ${f##*/} (a package would start its own daemon)" >&2; missing=1 ;;
  esac
done
[ "$missing" = 0 ] || { echo "post-build: image incomplete, refusing to build" >&2; exit 1; }
