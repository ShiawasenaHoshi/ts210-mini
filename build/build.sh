#!/bin/sh
# Host-side wrapper: build everything inside Docker. Run from anywhere (macOS or Linux).
#   build/build.sh image      Buildroot: toolchain, kernel, initramfs  (first run ~1 h)
#   build/build.sh kconfig    regenerate board/ts210/linux.config from linux.fragment
#   build/build.sh qemu       QEMU test kernel
#   build/build.sh test [full] QEMU tests: quick by default, full before deploying
#   build/build.sh legal      sources and licenses of all packages -> out/legal-info.tar
#   build/build.sh shell      interactive shell in the build container
# Work tree lives in the Docker volume ts210-mini-work (Buildroot needs a case-sensitive FS).
# Results are copied to out/ in the repo (git-ignored).
set -eu
REPO=$(cd "$(dirname "$0")/.." && pwd)
BR_VERSION=2026.02.3
IMAGE=ts210-mini-build
docker build -q -t $IMAGE "$REPO/build" >/dev/null
mkdir -p "$REPO/out"
run() {
  docker run --rm ${TTY:-} ${EXTRA:-} --privileged -v ts210-mini-work:/work -v "$REPO":/src -v "$REPO/out":/out \
    -e BR_VERSION=$BR_VERSION -e QEMU_WORK=${QEMU_WORK:-/work/qemu} $IMAGE sh -euc "$1"
}
prep='
  mkdir -p /work/dl /work/ccache
  if [ ! -d /work/buildroot-$BR_VERSION ]; then
    wget -q -O /work/dl/br.tar.xz https://buildroot.org/downloads/buildroot-$BR_VERSION.tar.xz
    # sha256 from https://buildroot.org/downloads/buildroot-2026.02.3.tar.xz.sign (checked 2026-12-18)
    echo "5a59e7501b0b4ec52c41f4bfa79412320e0b37eae5f719605a258e8d0c6fc7fb  /work/dl/br.tar.xz" | sha256sum -c - || exit 1
    tar -C /work -xf /work/dl/br.tar.xz
  fi
'
case "${1:-image}" in
image)
  run "$prep
    cd /work/buildroot-\$BR_VERSION
    export FORCE_UNSAFE_CONFIGURE=1
    make -s O=/work/output-next BR2_EXTERNAL=/src/build/br2-external ts210_defconfig
    sh /src/build/drop-old-kernel.sh
    # Buildroot silently drops options whose dependencies are missing: refuse to build then.
    bad=0; grep -E '^BR2_[A-Z0-9_]+=' /src/build/br2-external/configs/ts210_defconfig | while IFS= read -r l; do n=\${l%%=*}; grep -q \"^\$n=\" /work/output-next/.config || echo \"DROPPED: \$l\"; done > /tmp/dropped
    [ ! -s /tmp/dropped ] || { cat /tmp/dropped; echo 'defconfig options dropped (missing dependencies)'; exit 1; }
    # Local packages (ts210d) are not rebuilt by Buildroot when their source changes: force it.
    make -s O=/work/output-next ts210d-dirclean
    rc=0; make O=/work/output-next > /work/br-build.log 2>&1 || rc=\$?
    tail -n 40 /work/br-build.log
    [ \$rc -eq 0 ] || { echo \"BUILD FAILED (\$rc), see /work/br-build.log\"; exit \$rc; }
    cd /work/output-next/images
    cp uImage rootfs.cpio.xz uInitrd mtd2-rootfs.bin sizes.txt SHA256SUMS /out/
    cat /work/output-next/images/sizes.txt" ;;
legal)
  # Sources and licenses of everything in the image: must go with every published binary (GPL).
  run "cd /work/buildroot-\$BR_VERSION
    export FORCE_UNSAFE_CONFIGURE=1
    make -s O=/work/output-next legal-info
    tar -C /work/output-next -cf /out/legal-info.tar legal-info; ls -la /out/legal-info.tar" ;;
kconfig)
  run "$prep
    cd /work/buildroot-\$BR_VERSION
    export FORCE_UNSAFE_CONFIGURE=1
    make -s O=/work/output-next BR2_EXTERNAL=/src/build/br2-external ts210_defconfig
    sh /src/build/drop-old-kernel.sh
    # Kernel config needs a pristine tree (Buildroot builds in-tree): reset it, regenerate,
    # reset again so the next image build starts from the new config.
    make -s O=/work/output-next linux-dirclean
    make -s O=/work/output-next linux-extract
    sh /src/build/gen-kconfig.sh \$(ls -d /work/output-next/build/linux-6.* | grep -v headers | head -1) \
      /src/build/br2-external/board/ts210/linux.fragment /src/build/br2-external/board/ts210/linux.config
    make -s O=/work/output-next linux-dirclean" ;;
qemu)  run "sh /src/build/qemu-kernel.sh; cp /work/images/qemu-* /out/" ;;
test)  run "cp /src/tests/qemu/run-tests.sh /tmp/t.sh && exec sh /tmp/t.sh ${2:-quick}" ;;
shell) TTY=-it run "bash" ;;
*) echo "unknown command: $1" >&2; exit 2 ;;
esac
