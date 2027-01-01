#!/usr/bin/env python3
"""Dump Xiaomi Mi Smart Speaker Lite (L05G/AS05G) SPI NAND via U-Boot serial (md.b).

Layout (absolute offsets from `mtdparts`):
  0x0000000 bootloader 2M   | 0x00200000 reserved 6M (env/keys/dtb/bbt)
  0x00800000 tpl 8M (FIP x2 copies) | 0x01000000 recovery | 0x01a00000 boot
  0x02600000 system 16M | 0x03600000 chrome 68M | 0x07a00000 factory 4M
  0x07e00000 data 130M
Dump sizes truncated where tails probed as 0xFF padding.

Per chunk: nand read -> crc32 (verify) -> md.b (stream hex) -> parse -> file.
Resumable. Final per-partition crc32 check against U-Boot.

Usage: dump_serial.py <outdir> [--parts a,b,c] [--chunk MiB] [--only-check]
"""
import sys, os, re, time, zlib, serial

PORT, BAUD = "/dev/ttyUSB0", 115200
LOADADDR = 0x02000000
PROMPT = b"axg_s420_v1_gva#"

# (name, abs_offset, dump_size) — quick ones first, chrome last
PARTS = [
    ("bootloader", 0x0000000, 0x00200000),   # 2 MiB
    ("reserved",   0x0020000, 0x00600000),   # 6 MiB env/keys/dtb/bbt
    ("tpl",        0x0800000, 0x00800000),   # 8 MiB
    ("recovery",   0x1000000, 0x00900000),   # 9 MiB (tail FF)
    ("boot",       0x1A00000, 0x00A00000),   # 10 MiB (tail FF)
    ("system",     0x2600000, 0x00A00000),   # 10 MiB (tail FF)
    ("factory",    0x7A00000, 0x00400000),   # 4 MiB (full)
    ("chrome",     0x3600000, 0x03000000),   # 48 MiB (tail FF)
    ("data",       0x7E00000, 0x08200000),   # 130 MiB (full, optional)
]

class UB:
    def __init__(self):
        self.s = serial.Serial(PORT, BAUD, timeout=0.2)
    def raw_cmd(self, text, idle=3.0, maxwait=7200):
        self.s.reset_input_buffer()
        self.s.write((text + "\r").encode())
        buf = b""
        t0 = time.time(); last = time.time()
        while True:
            c = self.s.read(65536)
            if c:
                buf += c; last = time.time()
            elif buf and time.time() - last > idle:
                break
            elif time.time() - t0 > maxwait:
                break
            if PROMPT in buf and time.time() - last > 0.4:
                break
        return buf
    def ensure_prompt(self, wait=20.0):
        t0 = time.time()
        while time.time() - t0 < wait:
            self.s.write(b"\r")
            time.sleep(0.4)
            c = self.s.read(65536)
            if PROMPT in c:
                return True
        return False
    def md_b(self, addr, size):
        """Stream md.b, carry lines across read boundaries, return exactly size bytes."""
        self.s.reset_input_buffer()
        self.s.write((f"md.b {addr:#x} {size:#x}\r").encode())
        out = bytearray(); carry = b""
        t0 = time.time(); last = time.time()
        rx = re.compile(rb"^[0-9a-fA-F]{6,16}: ")
        while len(out) < size:
            c = self.s.read(65536)
            if c:
                last = time.time()
                data = carry + c
                *lines, carry = data.split(b"\n")
                for line in lines:
                    line = line.rstrip(b"\r").rstrip()
                    m = rx.match(line + b" ")
                    if not m:
                        continue
                    left = line[m.end():].split(b"|")[0]
                    for h in re.findall(rb"[0-9a-fA-F]{2}", left):
                        out.append(int(h, 16))
                        if len(out) >= size:
                            break
                    if len(out) >= size:
                        break
            elif time.time() - last > 30.0:
                break
            elif time.time() - t0 > 7200:
                break
        return bytes(out[:size])

def crc32_hex(data):
    return f"{zlib.crc32(data) & 0xffffffff:08x}"

def main():
    outdir = sys.argv[1] if len(sys.argv) > 1 else "dump_serial"
    os.makedirs(outdir, exist_ok=True)
    want, chunk_mib, only_check = None, 1, "--only-check" in sys.argv
    args = sys.argv[2:]
    i = 0
    while i < len(args):
        if args[i] == "--parts": want = set(args[i+1].split(",")); i += 2
        elif args[i] == "--chunk": chunk_mib = int(args[i+1]); i += 2
        else: i += 1

    ub = UB()
    if not only_check and not ub.ensure_prompt():
        print("FATAL: no U-Boot prompt"); sys.exit(1)
    if not only_check:
        r = ub.raw_cmd("watchdog off")   # make sure no watchdog reset mid-dump
        print("watchdog off:", r.decode("utf-8", "replace").strip()[:80])

    chunk = chunk_mib << 20
    for name, off, size in PARTS:
        if want and name not in want:
            continue
        dest = os.path.join(outdir, name + ".img")
        have = os.path.getsize(dest) if os.path.exists(dest) else 0
        if have >= size:
            print(f"[skip] {name}: {size} bytes present")
            continue
        if only_check:
            continue
        t0 = time.time(); last_print = time.time()
        f = open(dest, "r+b" if have else "wb")
        f.seek(have); f.truncate(have)
        pos = have
        print(f"[{name}] start at {pos:#x} / {size:#x} (off={off:#x})", flush=True)
        fails = 0
        while pos < size:
            ln = min(chunk, size - pos)
            r = ub.raw_cmd(f"nand read {LOADADDR:#x} {off + pos:#x} {ln:#x}", idle=5.0)
            if PROMPT not in r:
                print(f"  !! no prompt after nand read at {pos:#x}: {r[-80:]!r}")
                if not ub.ensure_prompt():
                    print("  !! lost console, aborting (resume later)"); f.close(); sys.exit(2)
            rc = ub.raw_cmd(f"crc32 {LOADADDR:#x} {ln:#x}", idle=5.0)
            m = re.search(rb"==>\s*([0-9a-fA-F]{8})", rc)
            ub_crc = m.group(1).decode() if m else "?"
            data = ub.md_b(LOADADDR, ln)
            if len(data) != ln:
                fails += 1
                print(f"  !! short md.b {len(data)}/{ln} at {pos:#x} (retry {fails})")
                if fails > 2:
                    print("  !! too many failures, aborting"); f.close(); sys.exit(2)
                continue
            fails = 0
            f.write(data); f.flush()
            my_crc = crc32_hex(data)
            if ub_crc != "?" and my_crc != ub_crc:
                fails += 1
                print(f"  !! CRC mismatch at {pos:#x}: uboot={ub_crc} mine={my_crc} (retry {fails})")
                if fails > 2:
                    print("  !! too many CRC failures, aborting"); f.close(); sys.exit(2)
                continue
            pos += ln
            if time.time() - last_print > 60 or pos >= size:
                rate = (pos - have) / max(1e-6, time.time() - t0) / 1024
                eta = (size - pos) / max(1e-9, rate) * 1024 / 3600
                print(f"  {pos >> 20} / {size >> 20} MiB  ({rate:.1f} KiB/s, ETA {eta:.1f} h)", flush=True)
                last_print = time.time()
        f.close()
        # final whole-partition crc check via U-Boot (full re-read into RAM)
        r = ub.raw_cmd(f"nand read {LOADADDR:#x} {off:#x} {size:#x}", idle=10.0, maxwait=600)
        rc = ub.raw_cmd(f"crc32 {LOADADDR:#x} {size:#x}", idle=10.0, maxwait=600)
        m = re.search(rb"==>\s*([0-9a-fA-F]{8})", rc)
        whole = zlib.crc32(open(dest, "rb").read()) & 0xffffffff
        ok = m and f"{whole:08x}" == m.group(1).decode()
        print(f"[{name}] DONE {size} bytes, file crc32={whole:08x}, uboot={m.group(1).decode() if m else '?'} {'OK' if ok else 'MISMATCH!'}", flush=True)
    print("ALL DONE")

if __name__ == "__main__":
    main()
