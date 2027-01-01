# Xiaomi AS05G / L05G (Mi Smart Speaker Lite 2021, codename `s420`)

A practical guide for two operations on the speaker:

1. **[Getting root access](ROOT.md)** — UART/U-Boot → ramfs shell →
   persistent dropbear SSH on port 2222.
   Script: [`get_root.sh`](get_root.sh)
2. **[Backing up the encrypted kernel/initramfs](BACKUP.md)** — dumping the
   boot partition (mtd3, 12 MiB) with an `ANDROID!`/`AMLSECU!` header parse
   and an optional split into the encrypted kernel/ramdisk/dtb sections.
   Script: [`backup_kernel.sh`](backup_kernel.sh)

## Hardware in a nutshell

| | |
|---|---|
| SoC | Amlogic AXG / A113X, quad Cortex-A53 @ ~1.6 GHz |
| RAM | 512 MiB DDR3 |
| Flash | SPI NAND 256 MiB (TC58NVG1S3HBAI4, 128 KiB erase blocks) |
| Kernel | aarch64, `Linux 4.9.113 #54 SMP PREEMPT` (Amlogic SDK) |
| Userspace | **32-bit ARM only** (Android-like MIUI for Speakers 1.52.40) |
| Boot | U-Boot 2015.01, prompt `axg_s420_v1_gva#`, autoboot window ≈1.3 s |
| USB | no connector (the BootROM USB oracle needs soldering first) |

## Quick start

```bash
# 0. environment variables (or the same-named flags in the scripts)
export DEVICE_IP=192.168.3.4 SSH_PORT=2222 SSH_KEY=$HOME/.ssh/l05g_ecdsa

# 1. root access (if SSH already works — configures the persistence idempotently)
./get_root.sh ssh          # over the existing SSH
./get_root.sh uart         # cold path: UART + U-Boot (needs pyserial)
./get_root.sh revert       # undo the persistence (remove overlay files)

# 2. back up the encrypted boot partition (kernel+ramdisk+dtb ciphertext)
./backup_kernel.sh            # -> out/boot.img + md5 + header parse
./backup_kernel.sh --split    # + kernel.enc / ramdisk.enc / dtb.enc
./backup_kernel.sh all        # all 8 NAND partitions + MD5SUMS

# 3. optional: the slow UART dump (no SSH needed, ~11.7 h for all partitions)
python3 dump_serial.py dump_serial_out
```

Both scripts run **locally** (from a Linux host that can reach the speaker
over the network; `uart` mode additionally needs a USB-TTL adapter on
`/dev/ttyUSB0`), ship a `--help`, are documented in-body, and need nothing
but `bash` + `ssh` (+ `python3`/`pyserial` for `uart` mode and the header
parse).

## NAND partition map

| mtd | name | size | mtdblock | contents |
|---|---|---|---|---|
| 0 | bootloader | 2 MiB | mtdblock0 | BL2 + env |
| 1 | tpl | 8 MiB | mtdblock1 | TrustZone/BL3x |
| 2 | recovery | 10 MiB | mtdblock2 | recovery |
| 3 | **boot** | **12 MiB** | **mtdblock3** | **encrypted kernel+ramdisk+dtb** |
| 4 | system | 16 MiB | mtdblock4 | squashfs (/init, init.rc, libs) |
| 5 | chrome | 68 MiB | mtdblock5 | squashfs (cast_shell etc.) |
| 6 | factory | 4 MiB | mtdblock6 | UBIFS (factory) |
| 7 | data | 130 MiB | mtdblock7 | UBIFS (`/data` = `/cache`) |

## More

- [`ROOT.md`](ROOT.md) — how root access works, all the pitfalls, the ramfs recipe.
- [`BACKUP.md`](BACKUP.md) — boot.img format, how it was decrypted,
  reference md5 of all partitions.
- [`dump_serial.py`](dump_serial.py) — the slow UART full-NAND dump
  (resumable, per-chunk CRC verified against U-Boot); superseded by the SSH
  dump of `backup_kernel.sh all`.
