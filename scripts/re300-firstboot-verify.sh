#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-or-later
# First-boot verification helper for TP-Link RE300 v1 running OpenWrt:
#   1. Verifies 192.168.1.1 is OpenWrt (join RE300-Setup Wi-Fi first)
#   2. Waits for JFFS2 /overlay formatting and captures hardware diagnostics
#   3. Prompts to set the OpenWrt root password immediately
set -euo pipefail
umask 077

OUTDIR="./backups/firstboot"

usage() {
  cat <<'EOF'
Usage: ./scripts/re300-firstboot-verify.sh [options] [ip]

Connect to a freshly flashed RE300 v1 over RE300-Setup Wi-Fi, wait for JFFS2
/overlay mounting, save hardware diagnostics and set the root password.

Arguments:
  ip                OpenWrt IP address (default: 192.168.1.1)

Options:
  --out-dir <dir>   Output directory for capture (default: ./backups/firstboot)
  -h, --help        Show this help
EOF
}

POSITIONAL=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    --out-dir) OUTDIR="${2:?--out-dir requires a value}"; shift 2 ;;
    --out-dir=*) OUTDIR="${1#*=}"; shift ;;
    -h|--help) usage; exit 0 ;;
    --) shift; POSITIONAL+=("$@"); break ;;
    -*) echo "Unknown option: $1" >&2; usage >&2; exit 2 ;;
    *) POSITIONAL+=("$1"); shift ;;
  esac
done

IP="${POSITIONAL[0]:-192.168.1.1}"
OUTFILE="$OUTDIR/openwrt-firstboot.txt"

mkdir -p "$OUTDIR"

ping_once() {
  if [[ "$(uname -s)" == "Darwin" ]]; then
    ping -c 1 -t 2 "$1" >/dev/null 2>&1
  else
    ping -c 1 -W 2 "$1" >/dev/null 2>&1
  fi
}

echo "Checking reachability of OpenWrt on $IP (confirm host Wi-Fi is joined to RE300-Setup)..."
while ! ping_once "$IP"; do
  echo "Cannot ping $IP yet. Confirm host Wi-Fi is joined to RE300-Setup."
  read -r -p "Press Enter to retry... "
done

SSH_OPTS=(
  -o StrictHostKeyChecking=no
  -o UserKnownHostsFile=/dev/null
  -o PubkeyAuthentication=no
  -o ConnectTimeout=10
)

echo "Waiting for JFFS2 /overlay to finish formatting (up to ~3 min on first boot), then capturing diagnostics from root@$IP ..."
ssh "${SSH_OPTS[@]}" "root@$IP" '
set +e
for i in $(seq 1 90); do
  mount | grep -q " on /overlay " && break
  sleep 2
done
mount | grep -q " on /overlay " && echo "OVERLAY_OK" || echo "OVERLAY_MISSING"
echo "=== openwrt_release ==="; cat /etc/openwrt_release
echo "=== model ==="; cat /tmp/sysinfo/model /tmp/sysinfo/board_name 2>/dev/null
echo "=== uname ==="; uname -a
echo "=== df_overlay ==="; df -h /overlay /
echo "=== proc_mtd ==="; cat /proc/mtd
echo "=== ip_link ==="; ip link
echo "=== iw_dev ==="; iw dev
echo "=== iw_list ==="; iw list | grep -E "Wiphy|Band|MHz|VHT|HT"
echo "=== leds ==="; ls -la /sys/class/leds/
echo "=== gpio ==="; cat /sys/kernel/debug/gpio 2>/dev/null
echo "=== uci_wireless ==="; uci show wireless | sed "s/\.key=.*/.key=<REDACTED>/; s/\.password=.*/.password=<REDACTED>/"
echo "=== dmesg ==="; dmesg
' > "$OUTFILE"

if ! grep -qx "tplink,re300-v1" "$OUTFILE"; then
  echo "ERROR: Target at $IP does not report board_name tplink,re300-v1 (not an RE300 v1). Check $OUTFILE." >&2
  exit 1
fi

if ! grep -qx "OVERLAY_OK" "$OUTFILE"; then
  echo "ERROR: JFFS2 /overlay did not mount within 180s on $IP. Check $OUTFILE before proceeding." >&2
  exit 1
fi

echo ""
echo "=== Quick summary ==="
grep -E "DISTRIB_DESCRIPTION|re300|/overlay|Wiphy|link/ether" "$OUTFILE" | head -n 30 || true
echo ""
echo "Full capture saved to: $OUTFILE"
echo ""
echo "Now set the OpenWrt root password on the RE300:"
ssh -t "${SSH_OPTS[@]}" "root@$IP" passwd

echo ""
echo "=== FIRST-BOOT VERIFICATION COMPLETE ==="
echo "RE300-Setup is an open Wi-Fi network; do not send credentials over plain HTTP."
echo "Configure your country code and encrypted Wi-Fi over SSH, or tunnel LuCI over SSH:"
echo "  ssh -L 8080:127.0.0.1:80 root@$IP"
echo "  then open http://127.0.0.1:8080"
