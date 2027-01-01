# Backing up the encrypted kernel / initramfs

## What lives where

The stock `boot.img` of the speaker is **not plaintext**: its payload
(kernel + ramdisk + dtb) is encrypted inside an **`AMLSECU!`** container
(AES-256-CBC + RSA-2048 signature; entropy 7.96 bits/byte). It resides
entirely in the NAND partition **`boot` (mtd3, 12 MiB,
`/dev/block/mtdblock3`)**.

That mtd3 is the source of the "encrypted kernel/initramfs": dumping it *is*
the backup. Everything else (`decrypted/kernel.gz`, `kernel_Image.bin`,
`ramdisk_rootfs.tar`, `initrd_clean2.uimg`) is a **derived artifact** of the
decryption (see below).

## boot.img format (verified on fw 1.52.40)

```
offset 0x000  "ANDROID!"   — legacy Android boot-img header
   +0x08  kernel_size    = 0x69b000   (6,926,336 B, padded)
   +0x0c  kernel_addr    = 0x01080000
   +0x10  ramdisk_size   = 0x27f800   (2,619,392 B)
   +0x14  ramdisk_addr   = 0x01000000
   +0x18  tags_addr      = 0xc000     (dtb/second-stage size)
   +0x20  page_size      = 0x100 (256) — for parsing only, not for booting
offset 0x400  "AMLSECU!"   — encryption container
   +0x08  version        = 0x905
   +0x0c  sections       = 3
   +0x10  build date     = "2022021815005655"
   +0x20  header_size    = 0x800
   +0x24  kernel raw size= 0x69addd   (gzip stream)
   +0x28  kernel padded  = 0x69b000
   then  — the section table (0x60 B per entry):
       [end_offset, raw_size, padded_size, 0x800, padded_size] ×3 plus 32
       bytes of key/signature material (identical for all sections)
```

Ciphertext layout inside the image:

| section | file offset | padded size | raw size | plaintext after decryption |
|---|---|---|---|---|
| kernel | `0x000800` | `0x69b000` | `0x69addd` | gzip → ARM64 `Image` (18,614,784 B) |
| ramdisk | `0x69b800` | `0x27f800` | `0x27f0b4` | gzip → cpio: `/init`, `/init.rc`, `/lib`, `/sbin`, `*.ko` |
| dtb | `0x91b000` | `0xc000` | `0xb7fa` | FDT (`/proc/device-tree`) |
| tail | `0x927000` | up to `0xc00000` | — | zeros |

md5 of the reference mtd3 dump (fw 1.52.40): **`e43d46822b83c1ba7f48e841a8555781`**.

## How it was decrypted (briefly)

There is no direct decryptor; **U-Boot was used as a decryption oracle**:

1. In U-Boot: `imgread kernel boot 0x1080000` + `imgread dtb boot 0x1000000`
   + `bootm 0x1080000`.
2. `bootm` passes 3 RSA checks and fails on the 4th (`Sig Check 1343`),
   **but the kernel is already decrypted in place** at `0x1080800`
   (gzip `1f 8b` shows up).
3. The decrypted kernel is captured through a NAND scratch area: `nand write`
   into the tail of the `chrome` partition (`0x6580000`), boot, read it back
   (see `dec_*.py`).

Decryption artifacts (kept in the project tree, `decrypted/`):
`kernel.gz`, `kernel_Image.bin`, `ramdisk_rootfs.tar`,
`initramfs_clean2.cpio.gz`, `initrd_clean2.uimg` (the working initrd for
`booti`), `boot_plain.img`.

Validity check: `booti 0x02000000 0x04000000 0x04400000` boots the decrypted
kernel + the rebuilt initrd → full stock Android (WiFi/SSH/cast_shell/miio).

## The `backup_kernel.sh` script

```bash
./backup_kernel.sh             # boot partition (mtd3) backup + md5 + header parse
./backup_kernel.sh --split     # + encrypted kernel.enc/ramdisk.enc/dtb.enc
./backup_kernel.sh all         # all 8 partitions + MD5SUMS (~62 s over SSH)
./backup_kernel.sh --help
```

What it does (default mode):

1. checks SSH (`root@$DEVICE_IP:$SSH_PORT`);
2. `ssh … "dd if=/dev/block/mtdblock3 bs=65536" > out/boot.img`
   (on-device busybox `dd` understands **no `bs=1M` suffixes** — explicit
   byte sizes only);
3. compares the md5 against the reference `e43d…781` (warn, not fail — it may
   legitimately change after a reflash);
4. python parse of the `ANDROID!`/`AMLSECU!` headers: prints the section layout;
5. with `--split` cuts boot.img into `kernel.enc` / `ramdisk.enc` / `dtb.enc`
   (exactly the ciphertext sections, per the table above).

The `all` mode additionally dumps mtd0..mtd7 into `out/` and writes
`MD5SUMS`. Reference md5 of the fw 1.52.40 dumps:

| mtd | name | file | md5 |
|---|---|---|---|
| 0 | bootloader | bootloader_full.img | `bb4381e2dd3b0180bc062ca253bcbae1` |
| 1 | tpl | tpl.img | `5796baec7bb59da7ea13459298b14716` |
| 2 | recovery | recovery.img | `0cdafb5d43b619f631266d94f89499f0` |
| 3 | boot | boot.img | `e43d46822b83c1ba7f48e841a8555781` |
| 4 | system | system.img | `3ced14a62868e2c682ef4327a0d9874d` |
| 5 | chrome | chrome.img | `b6d2fc882001234c651c4f062fa013ac` |
| 6 | factory | factory.img | `52703c09a06607bce682c48c2645da3f` |
| 7 | data | data.img | `f3dfe057266e2ede91aefc1d880f5ed9136052736` |

Environment variables / flags: `DEVICE_IP`, `SSH_PORT`, `SSH_KEY`, `OUT`
(output directory, default `./out`), `--split`, `--ip/--port/--key/--out`.

## Notes

- The mtd3 backup is **self-contained**: both the ciphertext and (via the
  U-Boot oracle) the plaintext can be recovered from it. Keep both.
- The `boot` partition was left untouched by the initrd rebuild: the working
  `initrd_clean2.uimg` lives in the free tail of `system` (mtd4 @ `0x9E0000`)
  and is read by U-Boot manually; the boot partition does not need to be
  restored for the booti boot.
- Dumping over SSH (~62 s for all partitions) instead of UART (~11.7 h) is
  the only sane scheme; the slow UART path is kept as
  [`dump_serial.py`](dump_serial.py) (resumable, per-chunk CRC verified
  against U-Boot). The resulting UART dump is not included in this repo: it
  was corrupted by the capture parser (md.b stride misread) and the SSH dump
  supersedes it.
