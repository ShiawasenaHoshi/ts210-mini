#!/usr/bin/env python3
"""Fake QNAP PIC for QEMU tests, behaving like the real one as far as we know.

- Connects to the guest's second serial port (QEMU unix socket) and logs every byte the guest sends
  (hex, one per line) to LOG.
- Watchdog armed from the start (U-Boot sends `uart1 0x68` before booting): if the guest does not
  send WDT_OFF (0x67) within PIC_WDT seconds, the line "WDT-FIRED" is logged (the real PIC would cut
  the power). Tests assert it never fires.
- Sends a temperature event (0x80 + t) every PIC_TEMP_PERIOD seconds with the current temperature
  (PIC_TEMP, changeable from the control FIFO with "temp N").
- Control FIFO CTL: one hex byte per line is sent as is ("40" = power button); "temp N" sets the
  periodic temperature.
  fake-pic.py SERIAL_SOCKET LOG CTL
"""
import os
import select
import socket
import sys
import time

serial_path, log_path, ctl_path = sys.argv[1:4]
WDT = float(os.environ.get("PIC_WDT", "240"))
PERIOD = float(os.environ.get("PIC_TEMP_PERIOD", "20"))
temp = int(os.environ.get("PIC_TEMP", "38"))

for _ in range(100):
    try:
        s = socket.socket(socket.AF_UNIX)
        s.connect(serial_path)
        break
    except OSError:
        time.sleep(0.2)
else:
    sys.exit("cannot connect to " + serial_path)
if not os.path.exists(ctl_path):
    os.mkfifo(ctl_path)
ctl = os.open(ctl_path, os.O_RDWR | os.O_NONBLOCK)
log = open(log_path, "a", buffering=1)

start = time.monotonic()
wdt_armed, next_temp, pending = True, start + PERIOD, b""
while True:
    now = time.monotonic()
    timeout = max(0.1, min(next_temp, start + WDT if wdt_armed else next_temp) - now)
    r, _, _ = select.select([s, ctl], [], [], timeout)
    if s in r:
        data = s.recv(256)
        if not data:
            break
        for b in data:
            log.write(f"{b:02x}\n")
            if b == 0x67:
                wdt_armed = False
    if ctl in r:
        pending += os.read(ctl, 256)
        while b"\n" in pending:
            line, pending = pending.split(b"\n", 1)
            line = line.strip().decode()
            if line.startswith("temp "):
                temp = int(line.split()[1])
            elif line:
                s.sendall(bytes([int(line, 16)]))
    now = time.monotonic()
    if wdt_armed and now - start >= WDT:
        log.write("WDT-FIRED\n")
        wdt_armed = False
    if now >= next_temp:
        code = 0x80 + temp if temp <= 70 else (0x38 if temp < 80 else 0x39)
        s.sendall(bytes([code]))
        next_temp = now + PERIOD
