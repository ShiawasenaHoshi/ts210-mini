# Build environment for the TS-210 image: Buildroot + kernel + QEMU tests.
FROM debian:bookworm@sha256:1d04200c2ece1d4d75a2a6f8e11ebce7d86a2ae28b34bb2c9cbb3ee9f4953e75
RUN apt-get update && apt-get install -y --no-install-recommends \
      build-essential bc bison flex cpio file rsync unzip wget git ca-certificates \
      python3 libssl-dev libelf-dev libncurses-dev u-boot-tools xz-utils lzop \
      qemu-system-arm gcc-arm-linux-gnueabi mdadm e2fsprogs fdisk dropbear-bin openssh-client kmod patch perl \
      libubootenv-tool smbclient nfs-common netbase nbdkit iproute2 ethtool \
    && rm -rf /var/lib/apt/lists/*
RUN useradd -m -u 1000 builder
WORKDIR /work
