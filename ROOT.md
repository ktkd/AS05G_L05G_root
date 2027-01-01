# Getting root access

## In short

The stock L05G firmware already ships dropbear (`/system/usr/bin/sshd` →
`dropbearmulti`), but it is **gated**: it only starts when
`ro.product.release.track=dev-channel`, while the stock device ships
`stable-channel`. The recipe (from
[duhow/xiaoai-patch issue #49](https://github.com/duhow/xiaoai-patch/issues/49),
same board `axg_s420_v1_gva`) is:

1. **Cold access** — UART (U-Boot) → boot into a busybox **ramfs shell** by
   replacing `bootargs` (reversible, no `saveenv`).
2. **Persistence** — from the ramfs shell, create files in the UBIFS overlay
   `/cache/.system.overlay/` (the upperdir of the `/system` overlay) and in
   `/data/ssh/`:
   - `build.prop` with `dev-channel` (opens the gate),
   - `etc/passwd` with `root::0:0:root:/root:/bin/sh` (passwordless root),
   - `usr/bin/start_wifi_bt.sh` plus the line launching `sshd -p 2222`,
   - `/data/ssh/authorized_keys` (host ECDSA key) and the host key.

After a reboot the root SSH comes up by itself and **survives every reboot**
(the overlay lives on the UBIFS `data` partition).

## Access channels

| channel | gives | notes |
|---|---|---|
| SSH `root@<ip> -p 2222` | root shell | after the persistence is set; **ECDSA P-256** key |
| UART `/dev/ttyUSB0` @ 115200 8N1 | U-Boot + ramfs shell | USB-TTL (CP210x); 921600 not accepted |
| USB | — | no connector; the BootROM `1b8e:c003` oracle needs soldering first |

Channel pitfalls:

- The old dropbear understands **only ECDSA / ssh-dss / ssh-rsa(SHA-1)**;
  ed25519 and rsa-sha2-* client keys **do not work** → generate the key with
  `-t ecdsa`.
- The U-Boot autoboot window is ≈ **1.2–1.4 s** — catch it by hammering keys
  **immediately** after `reboot`, without sleep.
- `/dev/ttyUSB0` is **exclusive**: minicom/ub.py/boot_ramfs.py cannot hold it
  at the same time.
- The sshd port is **2222**, not 22; root has an empty password.

## Cold path (UART → ramfs shell)

In U-Boot (prompt `axg_s420_v1_gva#`) — the issue #49 recipe:

```
setenv bootargs '<...> rootfstype=ramfs rdinit=/sbin/busybox console=ttyS0,115200
                 no_console_suspend earlycon=aml_uart,0xff803000'
run storeboot
```

The full `bootargs` string that does this (see `boot_ramfs.py` in the project
tree): the kernel gets the initrd from the boot partition, unpacks it as
rootfs, and `rdinit=/sbin/busybox` with `-- ash -c "…"` mounts
proc/sys/devtmpfs plus the squashfs `/system`, installs the busybox applets
and hands over an interactive **root ash**. From there both `/data`
(ubiattach mtd7) and the overlay are visible — i.e. all persistence files can
be created.

This is exactly what `get_root.sh uart` automates:

```
reboot → catch U-Boot prompt → setenv bootargs → run storeboot →
→ wait for ash → ship the base64 setup script → sh /tmp/setup_root.sh →
→ reboot
```

## Persistence files (what exactly gets created)

The UBI volume `cache` (mtd7) is mounted in Android as both `/cache` and
`/data` (the same UBIFS). Inside:

```
/data/ssh/authorized_keys              # host ECDSA pubkey, mode 600
/data/ssh/dropbear_ecdsa_host_key      # host key: sshd_keys -t ecdsa -f …
/data/.system.overlay/build.prop       # copy of /system/build.prop with
                                       #   ro.product.release.track=dev-channel
/data/.system.overlay/etc/passwd       # root::0:0:root:/root:/bin/sh
/data/.system.overlay/usr/bin/start_wifi_bt.sh
                                       # original + the line:
                                       #  /system/usr/bin/sshd \
                                       #    -r /data/ssh/dropbear_ecdsa_host_key \
                                       #    -B -E -p 2222 >> /data/ssh/dropbear.log 2>&1 &
```

At boot `/system` is mounted as an overlay
(`lowerdir=/system.ro, upperdir=/cache/.system.overlay`), so these three
files "grow" onto the stock system and survive reboots (an OTA that rewrites
`/system.ro` leaves the overlay files in place).

Check after a reboot:

```bash
ssh -i ~/.ssh/l05g_ecdsa -p 2222 root@<ip> 'getprop ro.product.release.track'
# → dev-channel
```

## The `get_root.sh` script

```bash
./get_root.sh [--help] [ssh|uart|revert]
```

| mode | what it does | dependencies |
|---|---|---|
| `ssh` (default) | configures the persistence **over a working SSH** (idempotent); at the end checks and optionally reboots (`--reboot`) | `ssh` |
| `uart` | the whole cold path: reboot → U-Boot → ramfs shell → configure → reboot | `python3` + `pyserial`, USB-TTL |
| `revert` | removes the 3 overlay files (system back to stock); the keys in `/data/ssh` stay | `ssh` |

Environment variables (or same-named flags):

| variable | default | meaning |
|---|---|---|
| `DEVICE_IP` | `192.168.3.4` | speaker IP |
| `SSH_PORT` | `2222` | dropbear port |
| `SSH_KEY` | `~/.ssh/l05g_ecdsa` | host ECDSA key |
| `PUBKEY` | `<SSH_KEY>.pub` | pubkey written to authorized_keys |
| `UART_PORT` | `/dev/ttyUSB0` | USB-TTL for uart mode |

Example full cycle on a "fresh" speaker (no SSH, UART available):

```bash
export DEVICE_IP=192.168.3.4
./get_root.sh uart            # soldered UART connected, speaker powered
sleep 60
ssh -i ~/.ssh/l05g_ecdsa -p 2222 root@192.168.3.4 uptime
```

## Undo

```bash
./get_root.sh revert     # rm overlay: build.prop, etc/passwd, start_wifi_bt.sh
# reboot → stable-channel again, sshd no longer starts
```

A full "factory" undo means re-flashing boot/system from the dump
(see [BACKUP.md](BACKUP.md)).

## Pitfalls (verified on the live device)

1. **Catching U-Boot after `reboot`**: the SSH session only dies when the
   speaker actually drops (~20-25 s), so `subprocess.run(ssh reboot)` hangs /
   gets killed before the command executes. The working recipe (as in
   `uboot_explore.py` / `catch.log`): `Popen(ssh reboot)` **non-blocking** →
   `sleep(1)` → `reset_input_buffer()` → hammer `" \r\x03"` every 0.15 s →
   confirm with one more CR. The autoboot window is ~1.3 s; hitting it is
   flaky → the script retries up to 3 cycles (cycles 2-3 send `reboot` over
   the UART port itself).
2. **busybox `reboot` has no `-f`**: `usage: reboot [-n] [-p] [rebootcommand]`
   — `reboot -f` in the ramfs shell prints usage and does NOT reboot (the
   device sat stuck in the ramfs shell until we caught this).
3. **The ramfs shell has no `/sbin/mount`**: the busybox applets are installed
   into `/bin` (`busybox --install -s /bin`), while `/sbin` is the initramfs
   sbin (ubiattach, nandwrite, …). In setup scripts use `/sbin/busybox <applet>`
   or plain names from PATH; `/sbin/ubiattach` is a separate binary and it is
   there.
4. **`ls /data` without `-a`** hides `.system.overlay/`, `.chrome.overlay/`,
   `.data/` — a "empty-looking" volume is actually full (classic
   dot-directory trap).
5. **Host key**: `sshd_keys -t ecdsa` generates ECDSA **nistp521** — the old
   dropbear server works with its own key, and OpenSSH clients too.
6. **The device can get stuck** in the ramfs shell / at the U-Boot prompt
   after an interrupted run — the script handles this with retry cycles (the
   serial `reboot` works from both the ramfs shell and the Linux console).
7. **Client key type**: the old dropbear rejects ed25519 / rsa-sha2 from the
   client — use an ECDSA P-256 key (or DSS / rsa-SHA1); the host key is
   generated on-device with `sshd_keys -t ecdsa`.

## What was verified end-to-end

- `./get_root.sh ssh` — idempotent persistence over a live SSH (+ `--reboot`).
- `./get_root.sh uart` — the full cold cycle: reboot → U-Boot → ramfs shell →
  ubiattach/mount → overlay files → `reboot` → SSH :2222 → `dev-channel` →
  150 processes (stock). Log: `uart_test.log` on the host with the UART.
- `./get_root.sh revert` → `./get_root.sh ssh` — undo and re-apply.
