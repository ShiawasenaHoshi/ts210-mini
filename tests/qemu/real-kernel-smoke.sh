#!/bin/sh
# Smoke test of the REAL TS-210 kernel (zImage + appended DTB) without the hardware.
# QEMU starts it the way U-Boot 1.1.4 does: ATAGs (memory, command line, initrd), no separate DTB.
# The kernel then decompresses itself, finds the appended kirkwood-ts219-6281 DTB, merges the ATAGs
# into it and starts setting up the board. Kirkwood is not emulated, so it stops soon after; but the
# first log lines are already in the kernel's log buffer in RAM. We dump RAM and look for them.
set -u
W=/work/qemu-smoke; IMG=/work/output-next/images
mkdir -p $W; cd $W
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "PASS: $*"; }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $*"; }
CMDLINE="console=ttyS0,115200 panic=10 smoke-marker-7319"
QEMU_AUDIO_DRV=none qemu-system-arm -M versatilepb -cpu arm926 -m 256 -nographic -no-reboot \
  -kernel $IMG/zImage.dtb -initrd $IMG/mtd2-rootfs.bin -append "$CMDLINE" \
  -qmp unix:$W/qmp,server,nowait -serial null > qemu.log 2>&1 &
Q=$!
sleep ${SMOKE_WAIT:-45}
python3 - "$W/qmp" "$W/ram.bin" <<'PY'
import json, socket, sys
s = socket.socket(socket.AF_UNIX); s.connect(sys.argv[1]); f = s.makefile("rw")
f.readline()  # greeting
def cmd(c, **a):
    f.write(json.dumps({"execute": c, "arguments": a} if a else {"execute": c}) + "\n"); f.flush()
    while True:
        r = json.loads(f.readline())
        if "return" in r or "error" in r:
            return r
cmd("qmp_capabilities"); cmd("stop")
print(cmd("pmemsave", val=0, size=0x10000000, filename=sys.argv[2]))
PY
kill $Q 2>/dev/null; wait $Q 2>/dev/null
strings -n 8 ram.bin > ram.txt
grep -m1 -a "Linux version 6\." ram.txt && ok "kernel decompressed and started (Linux version banner)" || bad "no Linux version banner"
grep -m1 -a "Machine model: QNAP TS219" ram.txt && ok "appended DTB found: QNAP TS219 family (kirkwood-ts219-6281)" || bad "appended DTB not used"
grep -m1 -a "Kernel command line:.*smoke-marker-7319" ram.txt && ok "ATAG command line merged into the DT" || bad "command line from ATAGs not seen"
grep -m1 -aE "Memory: [0-9]+K/26[0-9]+K|Memory: [0-9]+K/2621" ram.txt && ok "ATAG memory size (256 MB) merged" || bad "memory size from ATAGs not seen"
grep -m1 -aE "Calibrating delay loop \(skipped\).*BogoMIPS" ram.txt && ok "Kirkwood timer running (Orion, delay loop from timer)" || bad "no timer calibration line"
grep -m1 -aE "Freeing initrd memory: [0-9]+K" ram.txt && ok "flash rootfs image (xz + zero padding to 9 MiB) unpacked by the real kernel" || bad "initramfs not unpacked"
grep -aqE "Initramfs unpacking failed: [^%]" ram.txt && bad "kernel reports: Initramfs unpacking failed" || ok "no initramfs unpacking error"
echo "INFO: last kernel lines in RAM:"; grep -aE "^\[? *[0-9]|Kirkwood|mvebu|orion|Unable|panic|BUG" ram.txt | tail -5
echo "RESULT: $PASS passed, $FAIL failed (real-kernel smoke)"
[ $FAIL -eq 0 ]
