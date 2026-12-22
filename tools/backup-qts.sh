#!/bin/sh
# Read the whole flash of a NAS that still runs the stock QTS into backup/ (read-only on the NAS).
#   tools/backup-qts.sh admin@NAS-ADDRESS [DIR]        SSH_OPTS="..." for extra ssh options
# This backup is the only way back to QTS. It holds QNAP's code, your MAC and your serial number:
# keep it safe and never publish it.
set -eu
NAS=${1:?usage: backup-qts.sh admin@NAS-ADDRESS [DIR]}; D=${2:-backup}
C=/tmp/ts210-backup.$$
# One connection for everything: the password is asked once. shellcheck disable=SC2086
s() { ssh ${SSH_OPTS:-} -o ControlMaster=auto -o ControlPath=$C -o ControlPersist=60 "$NAS" "$@"; }
trap 'ssh -O exit -o ControlPath=$C "$NAS" 2>/dev/null || true' EXIT
[ ! -e "$D/SHA256SUMS" ] || { echo "$D already holds a backup: not overwriting it" >&2; exit 1; }
mkdir -p "$D"; chmod 700 "$D"
s cat /proc/mtd > "$D/proc-mtd.txt"
sum() { if command -v sha256sum >/dev/null 2>&1; then sha256sum "$@"; else shasum -a 256 "$@"; fi; }
while read -r n size name; do
  grep -q "^mtd$n: $size [0-9a-f]* \"$name\"" "$D/proc-mtd.txt" \
    || { echo "mtd$n is not \"$name\" of 0x$size bytes: this is not a TS-210 flash layout, stopping" >&2; exit 1; }
  # Twice: a dropped connection or a bad read must not end up in the only copy.
  s "cat /dev/mtdblock$n" < /dev/null > "$D/mtd$n.bin"
  s "cat /dev/mtdblock$n" < /dev/null > "$D/again.tmp"
  [ "$(wc -c < "$D/mtd$n.bin")" -eq $((0x$size)) ] && cmp "$D/mtd$n.bin" "$D/again.tmp" \
    || { echo "mtd$n: short read or two reads differ" >&2; exit 1; }
  echo "mtd$n $name: OK"
done <<'L'
0 00080000 U-Boot
1 00200000 Kernel
2 00900000 RootFS1
3 00300000 RootFS2
4 00040000 U-Boot Config
5 00140000 NAS Config
L
rm -f "$D/again.tmp"
( cd "$D" && sum mtd?.bin > SHA256SUMS )
echo "backup complete: $D (keep another copy somewhere else)"
