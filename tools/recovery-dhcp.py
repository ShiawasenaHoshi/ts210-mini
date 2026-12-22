#!/usr/bin/env python3
"""Minimal DHCP/BOOTP responder for the QNAP U-Boot recovery mode (Reset held at power-on).

U-Boot (code in mtd0, reviewed 2026-12-18) runs `dhcp` with vendor class "F_TS-210" and accepts the
OFFER only if bp_file starts with "F_TS-210"; then `tftpboot 0x800000 <bootfile>` and writes RAM
0xa00000.. (file offset 2 MiB) to flash 0x200000..0xffffff: the file must be a FULL 16 MiB flash image
whose first 2 MiB are ignored. No size/CRC checks; a failed download leaves the flash untouched. This answers ONLY that vendor class,
only on the direct cable, with: client IP, our TFTP server and the file name. Serve the file with
tools/tftp-serve.py (--allow the same client IP). Needs root (port 67).

  sudo tools/recovery-dhcp.py --iface en7 --iface-ip 192.168.77.10 --client-ip 192.168.77.2 --file F_TS-210
"""
import argparse
import socket
import sys
import struct

MAGIC = b"\x63\x82\x53\x63"


def options(raw):
    out, i = {}, 0
    while i < len(raw):
        code = raw[i]
        if code == 255:
            break
        if code == 0:
            i += 1
            continue
        ln = raw[i + 1]
        out[code] = raw[i + 2:i + 2 + ln]
        i += 2 + ln
    return out


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--iface", required=True, help="interface of the direct cable")
    ap.add_argument("--iface-ip", required=True, help="this computer's address on the cable (TFTP server)")
    ap.add_argument("--client-ip", required=True, help="address to give the NAS")
    ap.add_argument("--file", default="F_TS-210")
    ap.add_argument("--vendor", default="F_TS-210")
    a = ap.parse_args()
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    s.setsockopt(socket.SOL_SOCKET, socket.SO_BROADCAST, 1)
    # Pin broadcasts to the cable interface (otherwise they may leave through Wi-Fi).
    if sys.platform == "darwin":
        IP_BOUND_IF = 25
        s.setsockopt(socket.IPPROTO_IP, IP_BOUND_IF, socket.if_nametoindex(a.iface))
    else:                                   # Linux
        SO_BINDTODEVICE = 25
        s.setsockopt(socket.SOL_SOCKET, SO_BINDTODEVICE, a.iface.encode())
    s.bind(("0.0.0.0", 67))
    print(f"recovery DHCP/BOOTP: vendor {a.vendor} -> {a.client_ip}, file {a.file} from {a.iface_ip}", flush=True)
    while True:
        try:
            serve_one(s, a)
        except Exception as e:     # a malformed packet must not stop the server
            print(f"ignored bad packet: {e!r}", flush=True)


def serve_one(s, a):
    if True:
        pkt, src = s.recvfrom(1500)
        if len(pkt) < 240 or pkt[0] != 1:
            return
        xid = pkt[4:8]
        chaddr = pkt[28:44]
        opts = options(pkt[240:]) if pkt[236:240] == MAGIC else {}
        vendor = opts.get(60, b"").decode(errors="replace")
        mac = ":".join(f"{b:02x}" for b in chaddr[:6])
        if vendor != a.vendor:
            print(f"ignored {mac} (vendor class {vendor!r})", flush=True)
            return
        mtype = opts.get(53, b"\x00")[0]
        reply_type = {1: 2, 3: 5}.get(mtype)          # DISCOVER->OFFER, REQUEST->ACK; 0 = plain BOOTP
        if mtype and reply_type is None:
            return
        hdr = struct.pack("!BBBBIHH", 2, 1, 6, 0, struct.unpack("!I", xid)[0], 0, 0x8000)
        hdr += b"\0" * 4 + socket.inet_aton(a.client_ip) + socket.inet_aton(a.iface_ip) + b"\0" * 4
        hdr += chaddr + b"\0" * 64 + a.file.encode().ljust(128, b"\0")
        o = MAGIC
        if reply_type:
            o += bytes([53, 1, reply_type, 54, 4]) + socket.inet_aton(a.iface_ip)
            o += bytes([51, 4]) + struct.pack("!I", 3600)
        o += bytes([1, 4]) + socket.inet_aton("255.255.255.0")
        o += bytes([66, len(a.iface_ip)]) + a.iface_ip.encode()
        o += bytes([67, len(a.file)]) + a.file.encode() + b"\xff"
        s.sendto(hdr + o, ("255.255.255.255", 68))
        print(f"{mac}: {'BOOTP' if not mtype else {2: 'OFFER', 5: 'ACK'}[reply_type]} {a.client_ip}, file {a.file}", flush=True)


if __name__ == "__main__":
    main()
