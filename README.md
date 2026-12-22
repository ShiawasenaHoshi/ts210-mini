# ts210-mini

A small, quiet replacement system for the **QNAP TS-210** NAS (2010, Marvell 88F6281, 256 MB RAM).
QNAP stopped updating its firmware for this box years ago; this gives it a current Linux kernel and
keeps your disks and data exactly as they are.

Independent hobby project, not affiliated with or endorsed by QNAP Systems, Inc. "QNAP" is used only
to say which hardware this runs on. No QNAP code is included here.

> **Read this before you flash anything**
>
> - Tested on **one** TS-210 with QTS 4.2.6 and two disks in a mirror (RAID 1). Nothing else.
>   TS-219, TS-410 and other Kirkwood models look similar but have not been tried: do not use it on them.
> - That box runs the private tree this repository was made from. The changes made for publishing
>   (each NAS makes its own SSH host key, the MAC is read from the flash, keys are added to a finished
>   image) have been tested in QEMU, **not yet on hardware**.
> - A mistake can leave the NAS unbootable. The way back is QNAP's own Reset recovery over a cable, and
>   it needs **a backup of your own flash**, made before you start. No backup, no way back to QTS.
> - Have a second copy of data you care about. There is no warranty of any kind.

## What you get

- Linux 6.18 and Buildroot 2026.02; the whole system runs from RAM and fits the stock flash partitions.
- SMB through the in-kernel server (ksmbd). NFSv4 and rsync are there, off by default.
- The existing QTS data mirror is mounted as it is. Read-only until you allow writing.
- Disks sleep when idle, fan control, buttons and LEDs, SMART monitoring, poweroff on overheating.
- SSH with keys only, a firewall that lets in only private networks, no cloud, no web interface.
- Updates over SSH: written, read back, compared, rolled back if a write fails.
- A new SSH key can be added by holding the USB Copy button, without any computer that already has access.

## What does not work

- **Wake-on-LAN.** The mainline network driver does not support it on this board.
- No web interface, no apps, no DLNA, no external USB disks, no notifications.
- Only the QTS two-disk mirror layout is supported. No RAID 0, JBOD, single-disk or encrypted volumes.
- A replaced disk is not rebuilt automatically, and there is no guided procedure for it.

## Start here

1. [Install](docs/install.md): backup, rehearsal, flashing, way back to QTS.
2. [Use](docs/usage.md): shares, users, settings, keys, updates, what to do if you are locked out.
3. [Hardware notes](docs/hardware.md): flash layout, U-Boot, PIC controller, findings.

## Build

You need Docker, `make`, `python3` and about 20 GB of disk space. Everything is built from source.
The first build takes about an hour, later ones a few minutes.

```sh
make image                                # -> out/uImage, out/mtd2-rootfs.bin
make add-key KEY=~/.ssh/id_ed25519.pub    # your key goes into the finished image
```

`make` lists all targets. Images contain no SSH keys at all; the build refuses to produce one that does.

## Tests

`make verify` builds everything and boots it in QEMU on disks laid out like a real TS-210: normal and
degraded boots, writing, a real Linux SMB client, dead and slow disks, power cuts, flash updates with
rollback, and the real kernel up to the point where the emulated board ends. QEMU does not emulate the
Kirkwood board, so network, SATA, flash and PIC drivers are only proven on hardware.

## License

[GPL-3.0-or-later](LICENSE) for everything written here. Files in `build/br2-external/patches/` carry
the license of the project they patch (Linux: GPL-2.0). The PIC protocol and fan thresholds in `ts210d`
come from [qcontrol](https://packages.debian.org/source/sid/qcontrol) (GPL-3.0-or-later).

If you publish built images, you must also publish the sources of what is in them:
`make legal` collects them into `out/legal-info.tar`.
