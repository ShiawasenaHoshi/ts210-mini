#!/bin/sh
# Runs inside fakeroot, after Buildroot applied package permissions (busybox gets 4755 there).
set -eu
chmod u-s "$1/bin/busybox"
# Client mount helper from nfs-utils: not needed setuid on a server.
chmod u-s "$1/sbin/mount.nfs" 2>/dev/null || true
