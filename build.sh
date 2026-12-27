#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-or-later
# Scripted Docker build for TP-Link RE300 v1 on OpenWrt 25.12.
set -euo pipefail

REPO_DIR="$(cd "$(dirname "$0")" && pwd)"
OPENWRT_BRANCH="${OPENWRT_BRANCH:-openwrt-25.12}"
DOCKER_IMAGE="${DOCKER_IMAGE:-openwrt-re300-builder:bookworm}"
DOCKER_VOLUME="${DOCKER_VOLUME:-openwrt-re300-build}"
OUT_DIR="${OUT_DIR:-$REPO_DIR/bin}"
JOBS="${JOBS:-}"
FIRSTBOOT_WIFI=1
VANTAGE=1
VANTAGE_REPO="${VANTAGE_REPO:-https://github.com/anothaDev/luci-theme-vantage.git}"
# luci-theme-vantage v1.4.1
VANTAGE_COMMIT="${VANTAGE_COMMIT:-94995f023d6551c921c34f977f588779fd4d7dde}"
MT76_FIXES=1
WATCHDOG=1
REBUILD_IMAGE=0

usage() {
  cat <<'EOF'
Usage: ./build.sh [options]

Build OpenWrt 25.12 images for TP-Link RE300 v1 inside a Linux Docker container.
Output images are written to ./bin (or --out-dir).

Options:
  --no-firstboot-wifi   Omit the files/ RE300-Setup first-boot AP overlay
  --no-vantage          Omit the Vantage LuCI theme, dashboard and access-point add-on
  --no-mt76-fixes       Omit the backported mt7603/mt76x02 Wi-Fi driver fixes
  --no-watchdog         Omit the repeater Wi-Fi watchdog (re300-watchdog)
  --branch <branch>     OpenWrt git branch (default: openwrt-25.12)
  --jobs <n>            Parallel make jobs inside container (default: nproc)
  --out-dir <dir>       Host directory for output images (default: ./bin)
  --volume <name>       Docker volume for OpenWrt build tree (default: openwrt-re300-build)
  --image <name>        Docker builder image tag (default: openwrt-re300-builder:bookworm)
  --rebuild-image       Force rebuild of the Docker builder image
  -h, --help            Show this help
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --no-firstboot-wifi) FIRSTBOOT_WIFI=0; shift ;;
    --no-vantage) VANTAGE=0; shift ;;
    --no-mt76-fixes) MT76_FIXES=0; shift ;;
    --no-watchdog) WATCHDOG=0; shift ;;
    --branch) OPENWRT_BRANCH="${2:?--branch requires a value}"; shift 2 ;;
    --branch=*) OPENWRT_BRANCH="${1#*=}"; shift ;;
    --jobs) JOBS="${2:?--jobs requires a value}"; shift 2 ;;
    --jobs=*) JOBS="${1#*=}"; shift ;;
    --out-dir) OUT_DIR="${2:?--out-dir requires a value}"; shift 2 ;;
    --out-dir=*) OUT_DIR="${1#*=}"; shift ;;
    --volume) DOCKER_VOLUME="${2:?--volume requires a value}"; shift 2 ;;
    --volume=*) DOCKER_VOLUME="${1#*=}"; shift ;;
    --image) DOCKER_IMAGE="${2:?--image requires a value}"; shift 2 ;;
    --image=*) DOCKER_IMAGE="${1#*=}"; shift ;;
    --rebuild-image) REBUILD_IMAGE=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown option: $1" >&2; usage >&2; exit 2 ;;
  esac
done

command -v docker >/dev/null 2>&1 || { echo "ERROR: docker not found in PATH" >&2; exit 1; }
docker info >/dev/null 2>&1 || { echo "ERROR: Docker daemon is not reachable" >&2; exit 1; }

mkdir -p "$OUT_DIR"
OUT_DIR="$(cd "$OUT_DIR" && pwd)"

if [[ "$REBUILD_IMAGE" -eq 1 ]] || ! docker image inspect "$DOCKER_IMAGE" >/dev/null 2>&1; then
  echo "=== Building Docker image $DOCKER_IMAGE ==="
  docker build -t "$DOCKER_IMAGE" - <<'DOCKERFILE'
FROM debian:bookworm-slim
ENV DEBIAN_FRONTEND=noninteractive
RUN apt-get update && apt-get install -y --no-install-recommends \
    build-essential ca-certificates curl diffutils file flex bison g++ gawk \
    gettext git libncurses-dev libssl-dev patch perl python3 python3-distutils \
    python3-setuptools rsync swig unzip wget xz-utils zlib1g-dev zstd cpio bc \
    time locales \
 && sed -i 's/^# *en_US.UTF-8/en_US.UTF-8/' /etc/locale.gen && locale-gen \
 && rm -rf /var/lib/apt/lists/*
ENV LANG=en_US.UTF-8 LC_ALL=en_US.UTF-8
DOCKERFILE
fi

if ! docker volume inspect "$DOCKER_VOLUME" >/dev/null 2>&1; then
  docker volume create "$DOCKER_VOLUME" >/dev/null
fi

echo "=== Building OpenWrt ($OPENWRT_BRANCH) for TP-Link RE300 v1 (firstboot-wifi=$FIRSTBOOT_WIFI vantage=$VANTAGE) ==="

docker run --rm \
  -v "${DOCKER_VOLUME}:/build" \
  -v "${REPO_DIR}:/src:ro" \
  -v "${OUT_DIR}:/out" \
  -e "OPENWRT_BRANCH=${OPENWRT_BRANCH}" \
  -e "FIRSTBOOT_WIFI=${FIRSTBOOT_WIFI}" \
  -e "VANTAGE=${VANTAGE}" \
  -e "MT76_FIXES=${MT76_FIXES}" \
  -e "WATCHDOG=${WATCHDOG}" \
  -e "VANTAGE_REPO=${VANTAGE_REPO}" \
  -e "VANTAGE_COMMIT=${VANTAGE_COMMIT}" \
  -e "JOBS=${JOBS}" \
  -e "HOST_UID=$(id -u)" \
  -e "HOST_GID=$(id -g)" \
  "$DOCKER_IMAGE" \
  bash -euxc '
export GIT_AUTHOR_NAME=build GIT_AUTHOR_EMAIL=build@localhost
export GIT_COMMITTER_NAME=build GIT_COMMITTER_EMAIL=build@localhost
export FORCE_UNSAFE_CONFIGURE=1

TREE=/build/openwrt
mkdir -p /out

if [ ! -d "$TREE/.git" ]; then
  git clone --depth 1 --branch "$OPENWRT_BRANCH" https://github.com/openwrt/openwrt.git "$TREE"
fi

cd "$TREE"
git reset --hard HEAD
git clean -fd
git fetch --depth 1 origin "$OPENWRT_BRANCH"
git checkout -B re300-v1 FETCH_HEAD

# Apply OpenWrt ramips target patch (DTS, mt76x8.mk, 02_network)
git apply /src/patches/openwrt/0001-ramips-add-support-for-TP-Link-RE300-v1.patch

# Add tplink-safeloader RE300-V1 patch to tools/firmware-utils/patches/
mkdir -p tools/firmware-utils/patches
cp /src/patches/firmware-utils/0001-tplink-safeloader-add-TP-Link-RE300-v1.patch \
   tools/firmware-utils/patches/
rm -rf build_dir/host/firmware-utils*

# Backport upstream mt7603 / mt76x02 fixes that openwrt-25.12 does not carry.
# They sit on one mt76 revision, so stop if the branch has moved to another.
if [ "$MT76_FIXES" = "1" ]; then
  if ! grep -qx "PKG_SOURCE_VERSION:=39c960c3ada558b4c2e7915772483d3731573d09" package/kernel/mt76/Makefile; then
    echo "ERROR: mt76 revision changed; refresh patches/mt76 or use --no-mt76-fixes" >&2
    exit 1
  fi
  cp /src/patches/mt76/*.patch package/kernel/mt76/patches/
fi

# Optional first-boot setup AP overlay for Ethernet-less bringup
rm -rf files
if [ "$FIRSTBOOT_WIFI" = "1" ]; then
  cp -a /src/files files
  find files -name .DS_Store -delete
  chmod 755 files/usr/sbin/re300-firstboot-setup \
            files/etc/uci-defaults/99-re300-firstboot-wifi \
            files/etc/hotplug.d/ieee80211/99-re300-firstboot-wifi \
            files/etc/rc.local
  chmod 644 files/lib/upgrade/keep.d/re300-firstboot
  rm -f files/etc/init.d/re300-watchdog files/usr/sbin/re300-watchdog files/lib/upgrade/keep.d/re300-watchdog
fi

# Optional watchdog that recovers a repeater whose Wi-Fi has stopped
if [ "$WATCHDOG" = "1" ]; then
  install -D -m 755 /src/files/usr/sbin/re300-watchdog files/usr/sbin/re300-watchdog
  install -D -m 755 /src/files/etc/init.d/re300-watchdog files/etc/init.d/re300-watchdog
  install -D -m 644 /src/files/lib/upgrade/keep.d/re300-watchdog files/lib/upgrade/keep.d/re300-watchdog
fi

# Feeds: OpenWrt defaults, plus the Vantage LuCI feed pinned to a commit
cp feeds.conf.default feeds.conf
if [ "$VANTAGE" = "1" ]; then
  echo "src-git vantage ${VANTAGE_REPO}^${VANTAGE_COMMIT}" >> feeds.conf
fi

./scripts/feeds update -a
./scripts/feeds install -a

# Minimal 8 MiB flash config: LuCI light, drop PPP extras to maximize overlay space
cat > .config <<EOC
CONFIG_TARGET_ramips=y
CONFIG_TARGET_ramips_mt76x8=y
CONFIG_TARGET_ramips_mt76x8_DEVICE_tplink_re300-v1=y
CONFIG_PACKAGE_luci-light=y
# CONFIG_PACKAGE_ppp is not set
# CONFIG_PACKAGE_ppp-mod-pppoe is not set
# ramips/mt76x8 is a small_flash target, which drops Ed25519 from dropbear by
# default (RSA only). Vantage access-point pairing and modern clients need it.
CONFIG_DROPBEAR_ED25519=y
EOC
if [ "$VANTAGE" = "1" ]; then
  cat >> .config <<EOC
CONFIG_PACKAGE_luci-theme-vantage=y
CONFIG_PACKAGE_luci-app-vantage=y
CONFIG_PACKAGE_luci-app-vantage-aps=y
EOC
fi

make defconfig

# Confirm target device and 5 GHz driver are enabled
grep -qx "CONFIG_TARGET_ramips_mt76x8_DEVICE_tplink_re300-v1=y" .config
grep -qx "CONFIG_PACKAGE_kmod-mt76x2=y" .config
grep -qx "CONFIG_DROPBEAR_ED25519=y" .config
if [ "$VANTAGE" = "1" ]; then
  grep -qx "CONFIG_PACKAGE_luci-app-vantage-aps=y" .config
  grep -qx "CONFIG_PACKAGE_luci-theme-vantage=y" .config
fi

NJOBS="${JOBS:-$(nproc)}"
make download -j"$NJOBS"

if ! make -j"$NJOBS" BIN_DIR=/out; then
  echo "=== parallel build failed, retrying single-threaded verbose ==="
  make -j1 V=s BIN_DIR=/out
fi

if [ -n "${HOST_UID:-}" ] && [ "$HOST_UID" != "0" ]; then
  chown -R "${HOST_UID}:${HOST_GID:-$HOST_UID}" /out 2>/dev/null || true
fi

ls -lh /out/*re300*
sha256sum /out/*re300*.bin
'

echo ""
echo "Build complete. Verify images before flashing:"
VERIFY_ARGS=""
[[ "$FIRSTBOOT_WIFI" -eq 1 ]] || VERIFY_ARGS+=" --no-firstboot-wifi"
[[ "$VANTAGE" -eq 1 ]] || VERIFY_ARGS+=" --no-vantage"
[[ "$WATCHDOG" -eq 1 ]] || VERIFY_ARGS+=" --no-watchdog"
echo "  ./scripts/re300-verify-image.py$VERIFY_ARGS \"$OUT_DIR\""
