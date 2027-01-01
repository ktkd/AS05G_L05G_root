#!/usr/bin/env bash
#
# backup_kernel.sh — back up the ENCRYPTED kernel/initramfs of the
# Xiaomi AS05G/L05G speaker (boot partition mtd3 = ciphertext of
# kernel+ramdisk+dtb inside an ANDROID!/AMLSECU! container).
#
# Modes:
#   (default)  snapshot of the boot partition: out/boot.img + md5
#              + ANDROID!/AMLSECU! header parse
#   --split    + split boot.img into the encrypted sections:
#              kernel.enc / ramdisk.enc / dtb.enc
#   all        full dump of all 8 NAND partitions + MD5SUMS (~62 s over SSH)
#
# Env / flags (same names):
#   DEVICE_IP  (192.168.3.4)          speaker IP
#   SSH_PORT   (2222)                 dropbear port
#   SSH_KEY    (~/.ssh/l05g_ecdsa)    ECDSA key (old dropbear: ECDSA/DSS/rsa-SHA1 only)
#   OUT        (./out)                output directory
#
# Dependencies: bash, ssh, md5sum; header parsing uses python3 (stdlib only).
#
set -euo pipefail

DEVICE_IP="${DEVICE_IP:-192.168.3.4}"
SSH_PORT="${SSH_PORT:-2222}"
SSH_KEY="${SSH_KEY:-$HOME/.ssh/l05g_ecdsa}"
OUT="${OUT:-./out}"
SPLIT=0
MODE="boot"

# reference md5 of the dumps (fw 1.52.40; reference md5s in the dump README)
MD_BOOT="e43d46822b83c1ba7f48e841a8555781"
declare -A MTD_NAMES=( [0]=bootloader [1]=tpl [2]=recovery [3]=boot
                       [4]=system [5]=chrome [6]=factory [7]=data )
declare -A MTD_SIZES=(  [0]=2097152  [1]=8388608  [2]=10485760  [3]=12582912
                        [4]=16777216 [5]=71303168 [6]=4194304  [7]=136052736 )

usage() { awk 'NR==1{next} /^#/{sub(/^# ?/,"");print;next}{exit}' "$0"; }

while [[ $# -gt 0 ]]; do
    case "$1" in
        all)      MODE="all"; shift ;;
        --split)  SPLIT=1; shift ;;
        --ip)     DEVICE_IP="$2"; shift 2 ;;
        --port)   SSH_PORT="$2"; shift 2 ;;
        --key)    SSH_KEY="$2"; shift 2 ;;
        --out)    OUT="$2"; shift 2 ;;
        -h|--help) usage; exit 0 ;;
        *) echo "unknown arg: $1" >&2; usage; exit 1 ;;
    esac
done

SSH_OPTS=(-i "$SSH_KEY" -p "$SSH_PORT" -o StrictHostKeyChecking=no
          -o ConnectTimeout=6 -o LogLevel=ERROR)
dsh() { ssh "${SSH_OPTS[@]}" "root@$DEVICE_IP" "$@"; }

mkdir -p "$OUT"

echo "[backup] checking SSH root@$DEVICE_IP:$SSH_PORT ..."
dsh 'echo ok' >/dev/null || { echo "[backup] ERROR: SSH unreachable (need root first: get_root.sh)" >&2; exit 2; }

# ----------------------------------------------------------------------------
# dump a partition over SSH (busybox dd has no suffixes — explicit bs only)
# ----------------------------------------------------------------------------
dump_mtd() {  # $1 = mtd number, $2 = destination file
    local n="$1" dst="$2" size="${MTD_SIZES[$1]}"
    echo "[backup] mtd$n (${MTD_NAMES[$n]}, $size B) -> $dst"
    dsh "dd if=/dev/block/mtdblock$n bs=65536 2>/dev/null" > "$dst"
    local got
    got=$(stat -c %s "$dst")
    if [[ "$got" != "$size" ]]; then
        echo "[backup] WARN: size $got != $size" >&2
    fi
}

md5_check() { # $1 = file, $2 = reference md5 (optional), $3 = MD5SUMS line (optional)
    local f="$1" ref="${2:-}" sumline="${3:-}" m
    m=$(md5sum "$f" | cut -d' ' -f1)
    echo "[backup] md5 $(basename "$f") = $m"
    [[ -n "$sumline" ]] && echo "$sumline" >> "$OUT/MD5SUMS"
    if [[ -n "$ref" && "$m" != "$ref" ]]; then
        echo "[backup] WARN: md5 != reference $ref (image may have changed)" >&2
        return 1
    fi
    return 0
}

# ----------------------------------------------------------------------------
# ANDROID!/AMLSECU! header parse + optional split (python3 stdlib)
# ----------------------------------------------------------------------------
parse_boot() { # $1 = boot.img
    python3 - "$1" $SPLIT <<'PY'
import struct, sys
path, split = sys.argv[1], int(sys.argv[2])
d = open(path, 'rb').read()
assert d[:8] == b'ANDROID!', 'not an Android boot image'
ks, ka, rs, ra, tags = struct.unpack_from('<5I', d, 8)
extra = struct.unpack_from('<I', d, 0x1c)[0]
page = struct.unpack_from('<I', d, 0x20)[0]
print(f"[hdr] ANDROID!: kernel_size={ks:#x}@{ka:#x} ramdisk_size={rs:#x}@{ra:#x} "
      f"tags/dtb_size={tags:#x} +0x1c={extra:#x} page_size={page:#x}")
assert d[0x400:0x408] == b'AMLSECU!', 'no AMLSECU! container at 0x400'
ver, nsec = struct.unpack_from('<2I', d, 0x408)
date = d[0x410:0x420].split(b'\0')[0].decode()
hsize, kraw, kpad = struct.unpack_from('<3I', d, 0x420)
print(f"[hdr] AMLSECU!: ver={ver:#x} sections={nsec} date={date} "
      f"header_size={hsize:#x} kernel_raw={kraw:#x} kernel_padded={kpad:#x}")
# section table: kernel lives right after the container header, then
# 0x60 bytes per ramdisk/dtb entry:
#   [end_offset, raw_size, padded_size, 0x800, padded_size]
secs = []
off = hsize  # kernel starts right after the container header
secs.append(('kernel', off, ks, kraw))
off += ks
for i in range(nsec - 1):
    e = 0x480 + i * 0x60
    _end, raw, pad, _h, _p = struct.unpack_from('<5I', d, e)
    secs.append((['ramdisk', 'dtb'][i], off, pad, raw))
    off += pad
for name, o, padded, raw in secs:
    print(f"[sec] {name:8s} file[{o:#08x} .. {o+padded:#08x}) "
          f"padded={padded:#x} raw={raw:#x}")
if split:
    import os
    for name, o, padded, raw in secs:
        dst = os.path.join(os.path.dirname(path) or '.', f'{name}.enc')
        open(dst, 'wb').write(d[o:o+padded])
        print(f"[sec] wrote {dst} ({padded} B ciphertext)")
PY
}

# ----------------------------------------------------------------------------
case "$MODE" in
boot)
    dump_mtd 3 "$OUT/boot.img"
    md5_check "$OUT/boot.img" "$MD_BOOT" || true
    parse_boot "$OUT/boot.img"
    echo "[backup] done: $OUT/boot.img"
    ;;
all)
    : > "$OUT/MD5SUMS"
    for n in 0 1 2 3 4 5 6 7; do
        dump_mtd "$n" "$OUT/${MTD_NAMES[$n]}.img"
        md5_check "$OUT/${MTD_NAMES[$n]}.img" "" \
            "$(md5sum "$OUT/${MTD_NAMES[$n]}.img" | cut -d' ' -f1)  ${MTD_NAMES[$n]}.img" || true
    done
    parse_boot "$OUT/boot.img"
    echo "[backup] done: 8 partitions + $OUT/MD5SUMS"
    ;;
esac
