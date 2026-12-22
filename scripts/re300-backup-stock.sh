#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-or-later
# Stock flash backup helper for TP-Link RE300 v1:
#   1. Patches SSH into stock config.bin -> <out-dir>/config-ssh.bin
#   2. Waits while you restore config-ssh.bin in the stock Web UI (192.168.0.254)
#   3. Dumps device info and all /dev/mtd* partitions over a single SSH session
set -euo pipefail
umask 077

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PATCHER="$SCRIPT_DIR/re300-config-ssh.py"

DUMP_ONLY=0
OUTDIR="./backups/stock"

usage() {
  cat <<'EOF'
Usage: ./scripts/re300-backup-stock.sh [options] [config.bin] [ip]

Enable SSH via stock config backup/restore and dump device info plus all
/dev/mtd* partitions to a local directory.

Arguments:
  config.bin        Stock backup exported from Web UI (default: ./config.bin)
  ip                RE300 stock IP address (default: 192.168.0.254)

Options:
  --dump-only       Skip config.bin patching and go straight to SSH MTD dump
  --out-dir <dir>   Output directory for backups (default: ./backups/stock)
  -h, --help        Show this help
EOF
}

POSITIONAL=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    --dump-only) DUMP_ONLY=1; shift ;;
    --out-dir) OUTDIR="${2:?--out-dir requires a value}"; shift 2 ;;
    --out-dir=*) OUTDIR="${1#*=}"; shift ;;
    -h|--help) usage; exit 0 ;;
    --) shift; POSITIONAL+=("$@"); break ;;
    -*) echo "Unknown option: $1" >&2; usage >&2; exit 2 ;;
    *) POSITIONAL+=("$1"); shift ;;
  esac
done

CFG="${POSITIONAL[0]:-./config.bin}"
IP="${POSITIONAL[1]:-192.168.0.254}"

mkdir -p "$OUTDIR"
OUT_CFG="$OUTDIR/config-ssh.bin"

ping_once() {
  if [[ "$(uname -s)" == "Darwin" ]]; then
    ping -c 1 -t 2 "$1" >/dev/null 2>&1
  else
    ping -c 1 -W 2 "$1" >/dev/null 2>&1
  fi
}

tcp_open() {
  python3 -c '
import socket, sys
s = socket.socket()
s.settimeout(2.0)
try:
    s.connect((sys.argv[1], int(sys.argv[2])))
except OSError:
    sys.exit(1)
finally:
    s.close()
' "$1" "$2"
}

if [[ "$DUMP_ONLY" -eq 0 ]]; then
  if [[ ! -f "$CFG" ]]; then
    echo "ERROR: Config file not found: $CFG" >&2
    echo "Export Settings -> System Tools -> Backup & Restore -> Backup first." >&2
    exit 1
  fi

  if [[ "$(cd "$(dirname "$CFG")" && pwd)/$(basename "$CFG")" != "$(cd "$OUTDIR" && pwd)/config.bin" ]]; then
    cp -f "$CFG" "$OUTDIR/config.bin"
  fi

  echo "=== [1/3] Decrypting and enabling SSH in config.bin ==="
  python3 "$PATCHER" decrypt "$OUTDIR/config.bin" "$OUTDIR/config.xml"
  python3 "$PATCHER" enable-ssh "$OUTDIR/config.bin" "$OUT_CFG"

  echo ""
  echo "=== [2/3] Restore config-ssh.bin in the RE300 Web UI ==="
  echo "  1. Open http://$IP -> Settings -> System Tools -> Backup & Restore -> Restore"
  echo "  2. Select: $OUT_CFG"
  echo "  3. Wait ~1-2 min for reboot and dropbearkey host key generation."
  echo "  4. Confirm your host Wi-Fi is still connected to the RE300 network."
  echo ""
  read -r -p "Press Enter once http://$IP is back up... "
fi

while ! ping_once "$IP"; do
  echo "Cannot reach $IP yet. Confirm your host Wi-Fi is connected to the RE300."
  read -r -p "Press Enter to retry ping... "
done

echo "Waiting for Dropbear SSH (port 22) on $IP (freshly reset units take 30-90s to generate host keys)..."
SSH_UP=0
START_SEC="$SECONDS"
DEADLINE=$((START_SEC + 120))
while (( SECONDS < DEADLINE )); do
  if tcp_open "$IP" 22; then
    SSH_UP=1
    break
  fi
  ELAPSED=$((SECONDS - START_SEC))
  printf '\r  port 22 not reachable yet (%ds/120s)...' "$ELAPSED"
  (( SECONDS + 2 < DEADLINE )) && sleep 2 || break
done
echo ""
if [[ "$SSH_UP" -eq 0 ]]; then
  echo "ERROR: Port 22 not reachable after 120s on $IP. Check stock firmware version in Web UI." >&2
  exit 1
fi

echo ""
echo "=== [3/3] Dumping device info and all MTD partitions (enter your RE300 local password once) ==="

REMOTE_CMD='
echo "RE300_INFO_START"
echo "=== uname ==="; uname -a 2>&1 || true
echo "=== cpuinfo ==="; cat /proc/cpuinfo 2>&1 || true
echo "=== proc_mtd ==="; cat /proc/mtd 2>&1 || true
echo "=== dev_mtd ==="; ls -la /dev/mtd* 2>&1 || true
echo "=== device_info ==="; for f in /tmp/device-info /tmp/softinfo /tmp/device.info /etc/openwrt_release; do [ -f "$f" ] && echo "--- $f ---" && cat "$f"; done
echo "=== getfirm ==="; getfirm MODEL SOFTVERSION HARDVERSION SPECIAL_ID 2>&1 || true
echo "=== ifconfig ==="; ifconfig -a 2>&1 || true
echo "=== dmesg ==="; dmesg 2>&1 || true
echo "RE300_INFO_END"
while read dev size erasesize name; do
  case "$dev" in mtd[0-9]*:) ;; *) continue ;; esac
  m="${dev%:}"
  src="/dev/${m}ro"
  [ -e "$src" ] || src="/dev/$m"
  printf "RE300_MTD %s %s %s\n" "$m" "$size" "$name"
  cat "$src"
  printf "RE300_MTD_END %s\n" "$m"
done < /proc/mtd
echo "RE300_STREAM_DONE"
'

SSH_OPTS=(
  -o KexAlgorithms=+diffie-hellman-group1-sha1,diffie-hellman-group14-sha1
  -o HostKeyAlgorithms=+ssh-rsa
  -o StrictHostKeyChecking=no
  -o UserKnownHostsFile=/dev/null
  -o PubkeyAuthentication=no
  -o PreferredAuthentications=password,keyboard-interactive
  -o ConnectTimeout=10
)

PARSER_PY='
import hashlib, os, sys

FLASH_SIZE = 0x800000
outdir = sys.argv[1]
inp = sys.stdin.buffer

def fail(msg: str) -> None:
    print(f"ERROR: {msg}", file=sys.stderr)
    sys.exit(1)

line = inp.readline()
if not line:
    fail("Empty SSH stream")
while line and line.strip() != b"RE300_INFO_START":
    line = inp.readline()
if not line:
    fail("Did not receive RE300_INFO_START marker")

info_lines = []
while True:
    line = inp.readline()
    if not line:
        fail("Unexpected EOF inside info block")
    if line.strip() == b"RE300_INFO_END":
        break
    info_lines.append(line)

info_path = os.path.join(outdir, "info.txt")
with open(info_path, "wb") as f:
    f.writelines(info_lines)
print(f"Saved {info_path} ({sum(len(x) for x in info_lines)} bytes)")

# Parse expected partition table from captured /proc/mtd
expected_parts = []
in_proc_mtd = False
for raw in info_lines:
    s = raw.decode("utf-8", errors="replace").strip()
    if s == "=== proc_mtd ===":
        in_proc_mtd = True
        continue
    if in_proc_mtd and s.startswith("=== "):
        break
    if in_proc_mtd and s.startswith("mtd") and ":" in s:
        cols = s.split()
        if len(cols) >= 4:
            mtd_name = cols[0].rstrip(":")
            mtd_size = int(cols[1], 16)
            mtd_label = " ".join(cols[3:]).strip().strip("\"").replace("/", "_")
            expected_parts.append((mtd_name, mtd_size, mtd_label))

if not expected_parts:
    fail("No partitions found in captured /proc/mtd")

mtd0_sizes = [sz for name, sz, _ in expected_parts if name == "mtd0"]
if not mtd0_sizes or mtd0_sizes[0] != FLASH_SIZE:
    fail(f"Expected mtd0 size 0x{FLASH_SIZE:x} in /proc/mtd, got {mtd0_sizes}")

received_parts = []
saw_done = False
while True:
    line = inp.readline()
    if not line:
        fail("Unexpected EOF before RE300_STREAM_DONE")
    s = line.decode("utf-8", errors="replace").strip()
    if s == "RE300_STREAM_DONE":
        saw_done = True
        break
    if not s.startswith("RE300_MTD "):
        fail(f"Unexpected line in MTD stream: {s!r}")
    cols = s.split(" ")
    if len(cols) < 3:
        fail(f"Malformed RE300_MTD header: {s!r}")
    _, mtd, hexsize, *rest = cols
    label = " ".join(rest).strip().strip("\"").replace("/", "_")
    expected = int(hexsize, 16)
    buf = bytearray()
    while len(buf) < expected:
        chunk = inp.read(expected - len(buf))
        if not chunk:
            fail(f"Truncated read on {mtd}: got {len(buf)} of {expected} bytes")
        buf.extend(chunk)
    end_marker = inp.readline()
    if end_marker != f"RE300_MTD_END {mtd}\n".encode("ascii"):
        fail(
            f"Framing mismatch after {mtd} ({expected} B): "
            f"expected RE300_MTD_END {mtd}, got {end_marker!r}"
        )
    fname = f"{mtd}-{label}.bin" if label else f"{mtd}.bin"
    fpath = os.path.join(outdir, fname)
    with open(fpath, "wb") as f:
        f.write(buf)
    sha = hashlib.sha256(buf).hexdigest()[:12]
    print(f"  {fname:28s} {len(buf):>8d} B  sha256:{sha}  [OK]")
    received_parts.append((mtd, len(buf), label))

if not saw_done:
    fail("Stream did not terminate with RE300_STREAM_DONE")

exp_key = [(m, sz) for m, sz, _ in expected_parts]
got_key = [(m, sz) for m, sz, _ in received_parts]
if got_key != exp_key:
    fail(f"Received MTD set {got_key} does not match /proc/mtd {exp_key}")

mtd0_got = [sz for m, sz, _ in received_parts if m == "mtd0"]
if mtd0_got != [FLASH_SIZE]:
    fail(f"mtd0 dump size mismatch: {mtd0_got} != [{FLASH_SIZE}]")

print(f"All {len(received_parts)} MTD partitions verified against /proc/mtd and saved to {outdir}")
'

run_dump() {
  local user="$1"
  echo "Trying SSH as ${user}@${IP} ..."
  ssh "${SSH_OPTS[@]}" "${user}@${IP}" "$REMOTE_CMD" | python3 -c "$PARSER_PY" "$OUTDIR"
}

if ! run_dump admin; then
  echo ""
  echo "admin login or dump failed; retrying as root..."
  run_dump root
fi

echo ""
echo "=== STOCK BACKUP COMPLETE ==="
echo "Backups saved in: $OUTDIR"
echo "Verify the dump (especially mtd0 and radio) before flashing OpenWrt."
