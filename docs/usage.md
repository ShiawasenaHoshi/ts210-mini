# Use

Log in with `ssh root@ts210.local`. There is no root password. Settings are changed with `ts210-config`,
live in RAM first, and survive a reboot only after `ts210-config save`.

```sh
ts210-config show                 # defaults, your changes, effective values
ts210-config set KEY=VALUE ...
ts210-config apply                # firewall, shares; "apply net" for the network. The rest needs a reboot
ts210-config save
```

Every setting is explained in
[ts210.conf](../build/br2-external/board/ts210/overlay/etc/ts210.conf).

## First things to set

```sh
ts210-config set "TZ=CET-1CEST,M3.5.0,M10.5.0/3"   # your time zone as a POSIX string
ts210-config time $(date +%s)                      # or from your computer: make settime
ls /mnt/data                                       # the folders on your disks
ts210-config set "SHARES=Multimedia Public"        # only the folders named here are shared
ts210-config smb-user add alice                    # asks for a password
ts210-config save
```

Then open `smb://ts210.local` or `\\ts210.local`. Users of QTS are not carried over.

## Allow writing

The disks are read-only until you decide otherwise:

```sh
ts210-config set DISKS_RO=0 "SHARES_RW=Multimedia Public"
ts210-config save && reboot
```

On the first start in this mode the data mirror gets a write-intent bitmap, so a power cut costs a short
resync, not a full one. If a disk is missing or the file system is marked as damaged, the volume stays
read-only and the status light blinks red.

Per user: `SMB_USER_SHARES="tv=Multimedia"` limits a user to some shares, `SMB_READONLY_USERS=tv` makes
them read-only. Access without a password is off; `SMB_GUEST=1` allows reading.

## A new computer, or a lost key

Hold **USB Copy** for 5 seconds. The NAS beeps, its USB light blinks, and for 10 minutes it accepts one key:

```sh
ssh -p 2222 pair@ts210.local < ~/.ssh/id_ed25519.pub     # password: just press Enter
```

When it answers "received", press USB Copy briefly within 60 seconds. Two beeps: the key is added and saved.
If it answers "REFUSED: another key is already waiting", someone else was faster: do **not** press the button.

Remove a key with `ts210-config key list`, `ts210-config key del N`, `ts210-config save`.

## Locked out by a wrong setting

With the NAS running, hold **Reset** for 10 seconds. The saved settings, users and keys are erased and it
restarts with the defaults. A key put into the image with `make add-key` still works; otherwise use the
USB Copy button. The SSH host key is new afterwards, so ssh warns about it once.

## Update

```sh
make verify                              # builds the image and runs all tests; `make image` only builds
make add-key KEY=~/.ssh/id_ed25519.pub   # after the build; optional, saved keys stay anyway
make deploy NAS=ts210.local
make post-deploy NAS=ts210.local         # read-only health check
```

File services stop while the flash is written. If a write fails, the previous version is put back.

## Two volumes instead of a mirror

`ts210-split` turns the mirror into two separate volumes. It **erases one disk** and leaves you with a
single copy of everything. It refuses to start without a recent passed SMART long test and compares both
halves first, which took about 28 MB/s on this CPU: more than a day for 3 TB. Without `--yes` it only shows
what it would do. Read the header of the script before using it.
