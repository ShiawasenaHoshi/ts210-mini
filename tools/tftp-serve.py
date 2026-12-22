#!/usr/bin/env python3
"""Minimal read-only TFTP server for the TS-210 network boot (RFC 1350, octet mode, 512-byte blocks).

Serves files from one directory and listens on ONE address only (this computer's address on the direct
cable), so nothing on the home LAN can fetch or be offered boot images. No writes, no options,
no paths outside the directory.

  tools/tftp-serve.py --bind 192.168.77.10 --root out/tftp
  # U-Boot fetches ts210/uInitrd and ts210/uImage -> out/tftp/ts210/{uInitrd,uImage}
"""
import argparse
import os
import socket
import struct
import sys
import threading

OP_RRQ, OP_DATA, OP_ACK, OP_ERROR = 1, 3, 4, 5
BLOCK, TIMEOUT, RETRIES = 512, 2.0, 8


def error(sock, addr, code, msg):
    sock.sendto(struct.pack("!HH", OP_ERROR, code) + msg.encode() + b"\0", addr)


def serve_file(path, addr, bind):
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    s.bind((bind, 0))                     # new port for the transfer (TID), same address
    s.settimeout(TIMEOUT)
    sent = 0
    with open(path, "rb") as f:
        block = 1
        while True:
            data = f.read(BLOCK)
            pkt = struct.pack("!HH", OP_DATA, block & 0xFFFF) + data
            for _ in range(RETRIES):
                s.sendto(pkt, addr)
                try:
                    while True:
                        reply, raddr = s.recvfrom(1024)
                        if raddr != addr:
                            error(s, raddr, 5, "unknown transfer id")
                            continue
                        op, n = struct.unpack("!HH", reply[:4])
                        if op == OP_ACK and n == block & 0xFFFF:
                            break
                    break
                except socket.timeout:
                    continue
            else:
                print(f"  {addr[0]}: timeout at block {block}, giving up", flush=True)
                return
            sent += len(data)
            if len(data) < BLOCK:
                print(f"  {addr[0]}: sent {os.path.basename(path)} ({sent} bytes)", flush=True)
                return
            block += 1


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--bind", required=True, help="address to listen on (the cable, e.g. 192.168.77.10)")
    ap.add_argument("--root", required=True, help="directory to serve")
    ap.add_argument("--port", type=int, default=69)
    ap.add_argument("--allow", default="192.168.77.2", help="only this client may download (default: the NAS)")
    a = ap.parse_args()
    root = os.path.realpath(a.root)
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    s.bind((a.bind, a.port))
    print(f"TFTP read-only on {a.bind}:{a.port}, root {root}, client {a.allow}", flush=True)
    while True:
        try:
            handle(s, a, root)
        except OSError as e:          # link down etc.: keep serving
            print(f"socket error: {e}", flush=True)
        except Exception as e:         # malformed request
            print(f"bad request: {e!r}", flush=True)


def handle(s, a, root):
    if True:
        pkt, addr = s.recvfrom(1024)
        if len(pkt) < 4 or struct.unpack("!H", pkt[:2])[0] != OP_RRQ:
            error(s, addr, 4, "read requests only")
            return
        if addr[0] != a.allow:
            print(f"refused {addr[0]}", flush=True)
            error(s, addr, 2, "access violation")
            return
        parts = pkt[2:].split(b"\0")
        if len(parts) < 2:
            error(s, addr, 4, "malformed request")
            return
        name, mode = parts[0].decode(errors="replace"), parts[1].decode(errors="replace").lower()
        path = os.path.realpath(os.path.join(root, name.lstrip("/")))
        if mode != "octet" or not path.startswith(root + os.sep) or not os.path.isfile(path):
            print(f"{addr[0]}: not found or refused: {name!r} ({mode})", flush=True)
            error(s, addr, 1, "file not found")
            return
        print(f"{addr[0]}: {name}", flush=True)
        threading.Thread(target=serve_file, args=(path, addr, a.bind), daemon=True).start()


if __name__ == "__main__":
    sys.exit(main())
