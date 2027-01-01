#!/usr/bin/env bash
#
# get_root.sh — persistent root access (dropbear SSH :2222) for the
# Xiaomi AS05G/L05G (Mi Smart Speaker Lite 2021, axg_s420_v1_gva).
#
# Three modes:
#   ssh     (default) configure the persistence over a WORKING SSH (idempotent)
#   uart    cold path: reboot -> U-Boot prompt -> ramfs shell ->
#           configure -> reboot   (needs python3 + pyserial + USB-TTL)
#   revert  remove the overlay files (back to stock behavior)
#
# What gets configured (on-device, POSIX sh / busybox):
#   1) /data (UBIFS on mtd7) is mounted (in the ramfs shell: via ubiattach)
#   2) /data/ssh/authorized_keys  <- host ECDSA pubkey
#   3) /data/ssh/dropbear_ecdsa_host_key  (generated on-device if missing)
#   4) overlay /data/.system.overlay/:
#        build.prop               stable-channel -> dev-channel (dropbear gate)
#        etc/passwd               root::0:0:root:/root:/bin/sh
#        usr/bin/start_wifi_bt.sh + sshd launch line on port 2222
#
# Env / flags (same names):
#   DEVICE_IP   (192.168.3.4)          speaker IP
#   SSH_PORT    (2222)                 dropbear port
#   SSH_KEY     (~/.ssh/l05g_ecdsa)    host private ECDSA key
#   PUBKEY      (<SSH_KEY>.pub)        pubkey for authorized_keys
#   UART_PORT   (/dev/ttyUSB0)         USB-TTL adapter for uart mode
#   REBOOT_FLAG (--reboot)             in ssh mode: reboot and verify SSH
#
# Dependencies: bash, ssh; for uart mode: python3 + pyserial.
#
set -euo pipefail

DEVICE_IP="${DEVICE_IP:-192.168.3.4}"
SSH_PORT="${SSH_PORT:-2222}"
SSH_KEY="${SSH_KEY:-$HOME/.ssh/l05g_ecdsa}"
PUBKEY="${PUBKEY:-$SSH_KEY.pub}"
UART_PORT="${UART_PORT:-/dev/ttyUSB0}"
REBOOT_FLAG=""
MODE="ssh"

usage() { awk 'NR==1{next} /^#/{sub(/^# ?/,"");print;next}{exit}' "$0"; }

while [[ $# -gt 0 ]]; do
    case "$1" in
        ssh|uart|revert) MODE="$1"; shift ;;
        --ip)        DEVICE_IP="$2"; shift 2 ;;
        --port)      SSH_PORT="$2"; shift 2 ;;
        --key)       SSH_KEY="$2"; shift 2 ;;
        --pubkey)    PUBKEY="$2"; shift 2 ;;
        --uart)      UART_PORT="$2"; shift 2 ;;
        --reboot)    REBOOT_FLAG="--reboot"; shift ;;
        -h|--help)   usage; exit 0 ;;
        *) echo "unknown arg: $1" >&2; usage; exit 1 ;;
    esac
done

SSH_OPTS=(-i "$SSH_KEY" -p "$SSH_PORT" -o StrictHostKeyChecking=no
          -o ConnectTimeout=6 -o LogLevel=ERROR)
dsh() { ssh "${SSH_OPTS[@]}" "root@$DEVICE_IP" "$@"; }

# ----------------------------------------------------------------------------
# Device-side setup script (POSIX sh, runs ON the device).
# Works both in the dropbear shell (/data already mounted) and in the
# ramfs shell (/data is mounted right here via ubiattach).
# PUBKEY is injected below via an environment variable.
# ----------------------------------------------------------------------------
read -r -d '' SETUP_SH <<'SETUP_EOF' || true
#!/sbin/busybox sh
# --- persistent root setup for L05G (idempotent) ---
set -e
echo "[setup] device-side setup start"

BB=/sbin/busybox

# 1) mount /data (UBIFS volume on mtd7) if not mounted yet
if ! grep -q " /data " /proc/mounts 2>/dev/null; then
    echo "[setup] mounting /data (ubiattach mtd7)"
    /sbin/ubiattach /dev/ubi_ctrl -m 7 -d 7 2>/dev/null || true
    mkdir -p /data
    /sbin/busybox mount -t ubifs ubi7_0 /data
fi

# 2) overlay dir: /cache/.system.overlay == /data/.system.overlay
if [ -d /cache/.system.overlay ]; then
    OV=/cache/.system.overlay
else
    OV=/data/.system.overlay
fi
mkdir -p "$OV/etc" "$OV/usr/bin"

# 3) authorized_keys + host key
mkdir -p /data/ssh
if [ -n "${PUBKEY:-}" ]; then
    printf '%s\n' "$PUBKEY" > /data/ssh/authorized_keys
    chmod 600 /data/ssh/authorized_keys
    echo "[setup] authorized_keys written"
fi
if [ ! -f /data/ssh/dropbear_ecdsa_host_key ]; then
    echo "[setup] generating ECDSA host key"
    /system/usr/bin/sshd_keys -t ecdsa -f /data/ssh/dropbear_ecdsa_host_key
fi
chmod 600 /data/ssh/dropbear_ecdsa_host_key

# 4) build.prop: open the dropbear gate stable-channel -> dev-channel
if [ ! -f "$OV/build.prop" ]; then
    echo "[setup] seeding build.prop from /system"
    cp /system/build.prop "$OV/build.prop"
fi
$BB sed -i 's/ro.product.release.track=stable-channel/ro.product.release.track=dev-channel/' "$OV/build.prop"

# 5) etc/passwd: passwordless root
printf 'root::0:0:root:/root:/bin/sh\n' > "$OV/etc/passwd"

# 6) start_wifi_bt.sh: append the sshd launch (idempotent via marker)
if ! grep -q "persistent sshd" "$OV/usr/bin/start_wifi_bt.sh" 2>/dev/null; then
    echo "[setup] patching start_wifi_bt.sh"
    cp /system/usr/bin/start_wifi_bt.sh "$OV/usr/bin/start_wifi_bt.sh"
    cat >> "$OV/usr/bin/start_wifi_bt.sh" <<'SSHLine'

# --- persistent sshd (added via UART ramfs shell) ---
/system/usr/bin/sshd -r /data/ssh/dropbear_ecdsa_host_key -B -E -p 2222 >> /data/ssh/dropbear.log 2>&1 &
# --- end sshd ---
SSHLine
fi

sync
echo "[setup] SETUP_DONE"
SETUP_EOF

# ----------------------------------------------------------------------------
# mode ssh: configure the persistence over a working SSH
# ----------------------------------------------------------------------------
mode_ssh() {
    echo "[ssh] checking SSH root@$DEVICE_IP:$SSH_PORT ..."
    if ! dsh 'echo ok' >/dev/null 2>&1; then
        echo "[ssh] ERROR: SSH unreachable. On a fresh speaker use:" >&2
        echo "[ssh]   ./get_root.sh uart" >&2
        exit 2
    fi
    echo "[ssh] SSH ok, applying setup (idempotent)"
    local pub
    pub="$(cat "$PUBKEY")"
    printf '%s' "$SETUP_SH" | dsh "cat > /tmp/setup_root.sh; PUBKEY='$pub' /sbin/busybox sh /tmp/setup_root.sh"
    if [[ -n "$REBOOT_FLAG" ]]; then
        echo "[ssh] rebooting ..."
        dsh 'reboot' >/dev/null 2>&1 || true
        echo "[ssh] waiting 60s for SSH ..."
        for _ in $(seq 1 24); do
            sleep 5
            if dsh 'echo ok' >/dev/null 2>&1; then
                echo "[ssh] SSH is up:"
                dsh 'uptime; getprop ro.product.release.track'
                exit 0
            fi
        done
        echo "[ssh] WARN: SSH did not come up within 120s" >&2
        exit 3
    fi
    echo "[ssh] done. Verify: ssh -i $SSH_KEY -p $SSH_PORT root@$DEVICE_IP"
    echo "[ssh]       (if sshd has not started yet — a reboot is needed)"
}

# ----------------------------------------------------------------------------
# mode uart: cold path via U-Boot ramfs shell
# ----------------------------------------------------------------------------
mode_uart() {
    command -v python3 >/dev/null || { echo "need python3" >&2; exit 1; }
    python3 -u - "$UART_PORT" "$DEVICE_IP" "$SSH_PORT" "$SSH_KEY" "$PUBKEY" <<'PY_EOF'
import base64, subprocess, sys, time
try:
    import serial
except ImportError:
    sys.exit("need pyserial: pip install pyserial")

UART_PORT, DEVICE_IP, SSH_PORT, SSH_KEY, PUBKEY = sys.argv[1:6]
BAUD = 115200
UBOOT_PROMPT = b"axg_s420_v1_gva#"

# bootargs from the duhow/xiaoai-patch issue #49 recipe (ramfs busybox shell)
BOOTARGS = (
    "rootfstype=ramfs rdinit=/sbin/busybox console=ttyS0,115200 "
    "no_console_suspend earlycon=aml_uart,0xff803000 "
    '-- ash -c "/sbin/busybox mkdir -p /proc /sys /dev /system /bin; '
    "/sbin/busybox mount -t proc proc /proc; "
    "/sbin/busybox mount -t sysfs sysfs /sys; "
    "/sbin/busybox mount -t devtmpfs devtmpfs /dev; "
    "/sbin/busybox mount -t squashfs -o ro /dev/mtdblock4 /system; "
    "/sbin/busybox --install -s /bin; "
    'export LD_LIBRARY_PATH=/system/lib; exec /bin/ash"'
)

# The device-side setup script (same as in ssh mode) is passed via env vars.
# SETUP travels as base64 chunks (the script contains single quotes, so raw
# text would not survive echo-chunking).
import os
SETUP = os.environ["SETUP_SH_B64"]
PUB   = base64.b64decode(os.environ["PUBKEY_B64"]).decode()

def open_port():
    return serial.Serial(UART_PORT, BAUD, timeout=0.2)

def drain(s, secs):
    end = time.time() + secs
    buf = b""
    while time.time() < end:
        c = s.read(65536)
        if c:
            buf += c
    return buf

# 0) reboot: via SSH first (if reachable), otherwise ask for a power-cycle.
# The SSH session only dies when the speaker actually drops (~20-25 s), while
# the U-Boot autoboot window is ~1.3 s — so we must start hammering at once.
SSH_CMD = ["ssh", "-i", SSH_KEY, "-p", SSH_PORT,
           "-o", "StrictHostKeyChecking=no", "-o", "ConnectTimeout=4",
           "-o", "LogLevel=ERROR", f"root@{DEVICE_IP}"]
reach = False
for _ in range(3):
    try:
        r = subprocess.run(SSH_CMD + ["uptime"], capture_output=True, timeout=8)
        if r.returncode == 0:
            reach = True
            break
    except subprocess.TimeoutExpired:
        pass
    time.sleep(2)
# 1) open the port and CATCH the prompt with retries:
#    reboot -> hammer (60 s) -> repeat, up to 3 attempts.
# The autoboot window is ~1.3 s and hitting it is flaky (reboot jitter),
# hence up to 3 cycles. Hammer: " \r\x03" every 0.15 s (catch_uboot.py recipe).
s = open_port()
buf = b""
caught = False
for attempt in (1, 2, 3):
    if attempt == 1 and reach:
        print("[uart] rebooting via ssh (attempt 1) ...", flush=True)
        # Popen, NOT run: the ssh session dies with the speaker (~20-25 s) and
        # we must start hammering immediately (uboot_explore.py / catch.log).
        subprocess.Popen(SSH_CMD + ["reboot"],
                         stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    elif attempt == 1:
        if sys.stdin.isatty():
            input("[uart] SSH unreachable — power on / reboot the speaker and press Enter... ")
        else:
            print("[uart] stdin is not a tty — waiting for the prompt on the current boot")
    else:
        # ssh reboot did not happen (or the device is gone) — reboot over UART
        print(f"[uart] attempt {attempt}: sending reboot over serial ...", flush=True)
        s.write(b"reboot\r")
        time.sleep(2)
    last_key = 0.0
    time.sleep(1.0)
    s.reset_input_buffer()
    deadline = time.time() + 60
    while time.time() < deadline and not caught:
        now = time.time()
        if now - last_key > 0.15:
            s.write(b" \r\x03")
            last_key = now
        c = s.read(65536)
        if c:
            buf += c
            if UBOOT_PROMPT in buf:
                # confirm: one more CR must bring the prompt back
                time.sleep(0.3)
                s.write(b"\r")
                time.sleep(0.5)
                buf += s.read(65536)
                if UBOOT_PROMPT in buf:
                    caught = True
        if len(buf) > 1 << 20:
            buf = buf[-(1 << 19):]
    if caught:
        break
    print(f"[uart] attempt {attempt}: prompt not caught, retrying", flush=True)
if not caught:
    sys.stdout.write("[uart] ERROR: prompt not caught in 3 attempts; buf tail:\n")
    sys.stdout.write(buf.decode("utf-8", "replace")[-800:])
    sys.exit(1)
print("[uart] U-Boot prompt caught", flush=True)

# 2) setenv bootargs + verify
s.write(("setenv bootargs '%s'\r" % BOOTARGS).encode())
drain(s, 1.0)
s.write(b"printenv bootargs\r")
out = drain(s, 2.0).decode("utf-8", "replace")
if "rdinit=/sbin/busybox" not in out:
    print("[uart] WARN: bootargs may be truncated", file=sys.stderr)

# 3) run storeboot -> wait for the ramfs boot and the ash shell
s.write(b"run storeboot\r")
print("[uart] storeboot started, waiting ~40s for the ramfs shell ...")
drain(s, 40)

# 4) ship the setup script over as base64 chunks
s.write(b"rm -f /tmp/s.b64\r"); drain(s, 0.5)
CH = 480
for i in range(0, len(SETUP), CH):
    s.write(("echo -n '%s' >> /tmp/s.b64\r" % SETUP[i:i+CH]).encode())
    drain(s, 0.15)
s.write(b"base64 -d /tmp/s.b64 > /tmp/setup_root.sh\r"); drain(s, 1.0)

# 5) run it (the pubkey cannot travel via env here — inject with printf)
s.write(("printf '%%s\\n' '%s' > /tmp/pubkey.txt\r" % PUB).encode())
drain(s, 0.5)
s.write(b"PUBKEY=\"$(cat /tmp/pubkey.txt)\" /sbin/busybox sh /tmp/setup_root.sh\r")
print("[uart] running setup script ...")
out = drain(s, 20).decode("utf-8", "replace")
sys.stdout.write(out)
if "SETUP_DONE" not in out:
    sys.exit("[uart] ERROR: SETUP_DONE not seen")

# 6) reboot (busybox reboot has NO -f: usage = [-n] [-p] [rebootcommand])
s.write(b"reboot\r")
# confirm: wait for the BL2/BL31 banner (otherwise the command may not have landed)
deadline = time.time() + 25
seen = False
buf2 = b""
while time.time() < deadline and not seen:
    c = s.read(65536)
    if c:
        buf2 += c
        if b"reboot reason" in buf2 or b"AXG:BL1" in buf2:
            seen = True
if not seen:
    print("[uart] WARN: reboot banner not seen, resending reboot", flush=True)
    s.write(b"reboot\r")
print("[uart] rebooted. Waiting for SSH ...", flush=True)
time.sleep(30)
for _ in range(24):
    r = subprocess.run(["ssh", "-i", SSH_KEY, "-p", SSH_PORT,
                        "-o", "StrictHostKeyChecking=no", "-o", "ConnectTimeout=4",
                        "-o", "LogLevel=ERROR",
                        f"root@{DEVICE_IP}", "uptime"],
                       capture_output=True, text=True)
    if r.returncode == 0:
        print("[uart] SSH is up:", r.stdout.strip())
        sys.exit(0)
    time.sleep(5)
sys.exit("[uart] WARN: SSH not up after reboot")
PY_EOF
}

# ----------------------------------------------------------------------------
# mode revert: remove the overlay files
# ----------------------------------------------------------------------------
mode_revert() {
    echo "[revert] removing overlay files via SSH ..."
    dsh '
        OV=/cache/.system.overlay
        rm -f "$OV/build.prop" "$OV/etc/passwd" "$OV/usr/bin/start_wifi_bt.sh"
        sync
        echo reverted:
        ls -la "$OV" 2>/dev/null | head
    '
    echo "[revert] done. Reboot to take effect (stable-channel, no sshd)."
}

# ----------------------------------------------------------------------------
# hand SETUP_SH to the uart-mode python heredoc via env (base64)
# ----------------------------------------------------------------------------
export SETUP_SH_B64="$(printf '%s' "$SETUP_SH" | base64 -w0)"
export PUBKEY_B64="$(tr -d '\n' < "$PUBKEY" | base64 -w0)"

case "$MODE" in
    ssh)    mode_ssh ;;
    uart)   mode_uart ;;
    revert) mode_revert ;;
esac
