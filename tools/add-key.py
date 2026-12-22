#!/usr/bin/env python3
"""Put your public SSH key(s) into the system image, without rebuilding it.

The image (mtd2-rootfs.bin) is an xz initramfs padded with zeros to 9 MiB. The kernel unpacks any
further cpio archive that follows it, so the keys go into the padding as a small second archive.
Running it again replaces the keys added before.

  add-key.py IMAGE KEY.pub [KEY.pub ...] [--out FILE]

Without --out the image is changed in place, and SHA256SUMS next to it is updated (ts210-update
checks it on the NAS).
"""
import argparse
import hashlib
import os
import re
import sys

SIZE = 0x900000
KEY = re.compile(r"(ssh-ed25519|ssh-rsa|ecdsa-sha2-nistp(256|384|521)|sk-ssh-ed25519@openssh\.com|"
                 r"sk-ecdsa-sha2-nistp256@openssh\.com) [A-Za-z0-9+/]+=*( [^\x00-\x1f\x7f]*)?")


def entry(ino, name, mode, data=b""):
    nlink = 2 if mode & 0o040000 else 1
    fields = (ino, mode, 0, 0, nlink, 0, len(data), 0, 0, 0, 0, len(name) + 1, 0)
    out = b"070701" + b"".join(b"%08X" % f for f in fields) + name.encode() + b"\0"
    out += b"\0" * (-len(out) % 4) + data
    return out + b"\0" * (-len(out) % 4)


def read_keys(paths):
    keys = []
    for p in paths:
        with open(p, encoding="utf-8", errors="replace") as f:
            for line in f.read().splitlines():
                line = line.strip()
                if not line or line.startswith("#"):
                    continue
                if not KEY.fullmatch(line):
                    sys.exit(f"{p}: not a public SSH key (give the .pub file, never the private one)")
                keys.append(line)
    if not keys:
        sys.exit("no key found")
    return keys


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("image")
    ap.add_argument("key", nargs="+")
    ap.add_argument("--out")
    a = ap.parse_args()
    keys = read_keys(a.key)
    with open(a.image, "rb") as f:
        img = f.read()
    if len(img) != SIZE or img[:6] != b"\xfd7zXZ\0":
        sys.exit(f"{a.image}: not a 9 MiB mtd2-rootfs.bin")
    old = re.search(rb"YZ\0*(?=070701[0-9A-F]{104})", img)      # keys added earlier
    base = (img[:old.start() + 2] if old else img.rstrip(b"\0"))
    if not base.endswith(b"YZ"):                                # end of an xz stream
        sys.exit(f"{a.image}: no xz stream end found")
    base += b"\0" * (-len(base) % 4)
    cpio = (entry(1, "root", 0o040700) + entry(2, "root/.ssh", 0o040700)
            + entry(3, "root/.ssh/authorized_keys", 0o100600, ("\n".join(keys) + "\n").encode())
            + entry(0, "TRAILER!!!", 0))
    new = base + cpio
    if len(new) > SIZE:
        sys.exit("no room left in the image")
    new += b"\0" * (SIZE - len(new))
    out = a.out or a.image
    with open(out + ".tmp", "wb") as f:
        f.write(new)
    os.replace(out + ".tmp", out)
    sums = os.path.join(os.path.dirname(os.path.abspath(out)), "SHA256SUMS")
    if not a.out and os.path.exists(sums):
        name, digest = os.path.basename(out), hashlib.sha256(new).hexdigest()
        with open(sums) as f:
            lines = [f"{digest}  {name}\n" if ln.rstrip("\n").endswith("  " + name) else ln for ln in f]
        with open(sums, "w") as f:
            f.writelines(lines)
    print(f"{out}: {len(keys)} key(s) added")


if __name__ == "__main__":
    main()
