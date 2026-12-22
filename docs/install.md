# Install

Plan an evening. Steps 1 to 3 change nothing on the NAS, or write back what is already there.

You need a computer with macOS or Linux, `python3`, `make`, an Ethernet port or adapter, and a cable
going **straight** from it to the NAS for steps 2 to 4.

## How it works

The bootloader (U-Boot) copies the kernel from flash partition `mtd1` and the system from `mtd2` to RAM
and starts them. We replace the contents of these two and never touch U-Boot, its settings, or the disks.

If a system does not boot, U-Boot can rewrite the flash by itself: hold Reset while powering on, and it
asks the network (DHCP, then TFTP) for a file named `F_TS-210`, a full 16 MiB flash image. It writes
everything after the first 2 MiB, so U-Boot itself stays. Installation uses the same mechanism.

## 1. Back up the flash (NAS runs QTS)

Turn on SSH in the QTS control panel, then:

```sh
make backup-qts QTS=admin@NAS-ADDRESS
```

This reads all six flash partitions twice into `backup/` and compares them. It stops if the flash is not
laid out like a TS-210. Old QTS versions offer only old SSH algorithms; if ssh refuses to connect:

```sh
SSH_OPTS="-o HostKeyAlgorithms=+ssh-rsa -o PubkeyAcceptedAlgorithms=+ssh-rsa" make backup-qts QTS=admin@NAS-ADDRESS
```

Copy `backup/` to a second place. It contains QNAP's code, your MAC address and your serial number:
**never publish it**.

While QTS still runs, check that the mirror is healthy and that nothing you need exists only on this NAS.

## 2. Rehearse without writing anything

Give your computer the address `192.168.77.10` on the cable (`en7` and `eth0` are examples):

```sh
sudo ifconfig en7 alias 192.168.77.10 255.255.255.0    # macOS
sudo ip addr add 192.168.77.10/24 dev eth0             # Linux
make recovery-serve IMAGE=empty IFACE=en7              # serves an empty folder
```

Shut the NAS down and **unplug its power**. Always start recovery from there, never after a reboot: QTS
arms a watchdog before rebooting, and it could cut off the flash write. Hold Reset, plug in and power on,
let go after the beep. The server should show a DHCP request with class `F_TS-210`, then a request for
the file and "not found". Nothing is written. Power off and on again: QTS starts as usual.

If no request shows up, stop here. Check the cable, the interface name and your firewall (UDP 67 and 69).
On Linux, NetworkManager may drop the address (`nmcli device set eth0 managed no`), and `dnsmasq` or
`libvirt` may hold port 67.

## 3. Rehearse the way back

```sh
make recovery-qts                          # builds the QTS image from your backup
make recovery-serve IMAGE=qts IFACE=en7
```

Same procedure with Reset. This time the NAS downloads the file, writes it for a few minutes and restarts
into QTS. The contents are the same as before, so if this works, you have a tested way back. If the
download breaks off, nothing has been written: switch the power off and on and try again.

## 4. Install

Build the image, or put `uImage`, `mtd2-rootfs.bin` and `SHA256SUMS` from a release into `out/`. Then:

```sh
make add-key KEY=~/.ssh/id_ed25519.pub     # without a key you can only get in with the USB Copy button
make recovery-images                       # needs your backup/
make recovery-serve IMAGE=ours IFACE=en7
```

Unplug, hold Reset, power on, let go after the beep. After writing, the NAS restarts into the new system:
a short beep and a green status light. Then:

```sh
ssh root@192.168.77.2                      # always works over the direct cable
ts210-config save                          # keeps the SSH host key made on this first boot
```

Move the NAS to your router and go on with [usage.md](usage.md). When you are happy with it, run
`make recovery-good`: it keeps this image for `IMAGE=good`.

## If something goes wrong

| What you see | What to do |
|---|---|
| No ping on `192.168.77.2` after 5 minutes | Reset recovery with `IMAGE=qts` |
| Ping works, SSH does not | Clear the old address: `sudo arp -d 192.168.77.2`. Then try [key pairing](usage.md#a-new-computer-or-a-lost-key) |
| Restarts about every 5 minutes | The system does not get far enough to stop the watchdog: recovery with `IMAGE=qts` |
| MAC address looks random | Look for "factory MAC not found" in `logread`, then `ts210-config set MAC=...` |

## Back to QTS

Step 3 again. Your data stays as it is. The exception: after `ts210-split` (see [usage.md](usage.md)) the
disks are no longer a mirror. What QTS does with them then has not been tested; it might offer to rebuild
the mirror and erase the second volume.
