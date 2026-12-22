# Hardware notes

What was found on one TS-210 with QTS 4.2.6.

- Marvell 88F6281 (ARMv5TE, 800 MHz), 256 MB RAM, 16 MB SPI flash, 1 GbE (`mv643xx_eth`), two SATA bays.
- Device tree: mainline `kirkwood-ts219-6281`.

## Flash

| Partition | Size | Name | Used for |
|---|---|---|---|
| mtd0 | 512 KiB | U-Boot | never written |
| mtd1 | 2 MiB | Kernel | our kernel (uImage with appended device tree) |
| mtd2 | 9 MiB | RootFS1 | our system (xz initramfs, padded with zeros) |
| mtd3 | 3 MiB | RootFS2 | first two erase blocks: saved settings |
| mtd4 | 256 KiB | U-Boot Config | never written |
| mtd5 | 1.25 MiB | NAS Config | only read: the factory MAC address |

The kernel's device tree is patched so that U-Boot, U-Boot Config and NAS Config are read-only. In the
flash chip the order is mtd0, mtd4, mtd5, mtd1, mtd2, mtd3.

## U-Boot 1.1.4

```
bootcmd=uart1 0x68;cp.l 0xf8200000 0x800000 0x80000;cp.l 0xf8400000 0xa00000 0x240000;bootm 0x800000
bootargs=console=ttyS0,115200 root=/dev/ram initrd=0xa00000,0x900000 ramdisk=32768
```

- It passes ATAGs only, so the device tree is appended to the kernel.
- The kernel is loaded at `0x01400000`, above the initrd, so that unpacking does not overwrite it.
- `ethaddr` in its environment is a Marvell placeholder, not the real MAC.
- A ramdisk load address of 0 (`mkimage -T ramdisk -a 0`) overwrites the kernel.
- Reset recovery: DHCP with vendor class `F_TS-210`, then TFTP of the same file name. The file must be a full
  16 MiB image; flash from `0x200000` on is rewritten, the first 2 MiB are not. There is no checksum.

## PIC controller

On `/dev/ttyS1`, 19200 8N1: fan, lights, buzzer, power button, temperature, and a watchdog of about 5 minutes
that `uart1 0x68` in `bootcmd` arms. The system must send `0x67` to stop it. See
[ts210d.c](../build/br2-external/package/ts210d/src/ts210d.c).

## Findings

- **Wake-on-LAN** worked in QTS with QNAP's own driver. Mainline reports `Supports Wake-on: d`, so it does not.
- **Disk standby**: the Toshiba DT01ACA300 accepts the timer of `hdparm -S` and ignores it. `hdparm -y` works,
  so `ts210-spindown` watches for idle disks and sends that.
- **A read-only block device is not a barrier**: Linux 6.18 only warns. Assembling the QTS system arrays
  (partitions 1 and 4, with internal bitmaps) writes to them even in read-only mode. They are never assembled.
- **SMB memory**: with the default 8192 credits one client writing at full speed ran 256 MB of RAM out.
  256 credits limit it to 16 MB.
- **NIC receive ring**: raising it to 1024 made the port hang once per boot. It stays at the driver's 128.
