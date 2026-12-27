#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""
Pre-flash verifier for TP-Link RE300 v1 OpenWrt images.
Checks factory.bin, sysupgrade.bin and initramfs-kernel.bin against:
  - Stock nvrammanager (CheckUpgradeFile, checkSoftVersion 0x4055e0, support-list, partitions)
  - Stock U-Boot 1.1.3 do_bootm (0xbc00b398 LE kernel_len bug, load/ep, LZMA decompress)
  - OpenWrt mtdsplit_parse_tplink (no false rootfs magic at 4 KiB boundaries, clean hsqs offset)
  - OpenWrt SquashFS contents (optional first-boot AP overlay, reset button, mt76 firmware)
"""
import argparse
import hashlib
import lzma
import os
import re
import shutil
import struct
import subprocess
import tempfile

SALT = bytes.fromhex("7a2b15ed9b98596de504ab44ac2a9f4e")
FLASH_SIZE = 0x800000
FW_MAX = 0x7A0000  # 7808 KiB (0x20000..0x7c0000)

EXPECTED_SUPPORT_IDS = (
    "00000000",
    "45550000",
    "4A500000",
    "41550000",
    "42520000",
    "55530000",
    "45530000",
    "52550000",
    "43410000",
)


class VerificationError(RuntimeError):
    """Raised when an image fails a pre-flash safety check."""


def require(cond: bool, msg: str) -> None:
    if not cond:
        raise VerificationError(msg)


def check_tplink_v1_kernel(label: str, blob: bytes) -> tuple[int, int]:
    require(len(blob) >= 0x200, f"{label}: image smaller than 512-byte header ({len(blob)} B)")
    ver = struct.unpack_from(">I", blob, 0)[0]
    la_le, ep_le = struct.unpack_from("<II", blob, 0x74)
    kofs_be, klen_be, rofs_be = struct.unpack_from(">III", blob, 0x80)
    klen_le = struct.unpack_from("<I", blob, 0x84)[0]

    require(ver == 0x01000000, f"{label}: bad ver {hex(ver)}")
    require(la_le == 0x80000000, f"{label}: bad LE loadaddr {hex(la_le)}")
    require(ep_le == 0x80000000, f"{label}: bad LE entry {hex(ep_le)}")
    require(kofs_be == 0x200, f"{label}: bad kernel_ofs {hex(kofs_be)}")
    require(
        (klen_be & 0xFF) != 0,
        f"{label}: FATAL U-Boot bug! kernel_len {hex(klen_be)} ends in 0x00",
    )
    require(
        klen_le >= klen_be,
        f"{label}: FATAL U-Boot LE bug! LE {hex(klen_le)} < BE {hex(klen_be)}",
    )
    require(
        0x200 + klen_be <= len(blob),
        f"{label}: truncated kernel ({hex(0x200 + klen_be)} > {hex(len(blob))})",
    )

    # Simulate U-Boot LzmaDecode with min(klen_le, actual_avail)
    in_bytes = blob[0x200 : 0x200 + min(klen_le, klen_be)]
    dec = lzma.LZMADecompressor()
    kern = dec.decompress(in_bytes)
    require(dec.eof, f"{label}: LZMA did not reach EOF")
    require(len(dec.unused_data) <= 1, f"{label}: unexpected {len(dec.unused_data)} trailing bytes")
    require(kern[:0x400] == b"\x00" * 0x400, f"{label}: missing 0x400 nop slide at 0x80000000")
    require(kern[0x400:0x404] != b"\x00" * 4, f"{label}: no code at 0x80000400")
    require(b"tplink,re300-v1" in kern, f"{label}: DTB missing tplink,re300-v1")
    require(b"console=ttyS0,57600" in kern, f"{label}: DTB missing console=ttyS0,57600")
    require(b"tplink,firmware" in kern, f"{label}: DTB missing tplink,firmware")
    require(b"\x1c\x70\x17" in kern, f"{label}: kernel missing EN25QH64A JEDEC ID 1c 70 17")

    # Ensure no false rootfs magic at 4 KiB boundaries from 0x80000..kernel_end
    for off in range(0x80000, 0x200 + klen_be, 0x1000):
        m4 = blob[off : off + 4]
        require(m4 != b"hsqs", f"{label}: false hsqs magic inside kernel at {hex(off)}")
        require(
            m4 != b"\x85\x19\x01\xe0",
            f"{label}: false JFFS2 magic inside kernel at {hex(off)}",
        )

    print(
        f"[PASS] {label:22s} klen_be={hex(klen_be)} klen_le={hex(klen_le)} ({klen_le // 1048576} MiB) "
        f"uncomp={len(kern):,} B trailing={len(dec.unused_data)} B"
    )
    return klen_be, rofs_be


def check_factory(factory_path: str, check_firstboot_wifi: bool, check_vantage: bool = True, check_watchdog: bool = True) -> None:
    require(shutil.which("unsquashfs") is not None, "unsquashfs not found in PATH (install squashfs-tools)")

    with open(factory_path, "rb") as f:
        data = f.read()
    require(0x1814 <= len(data) <= 0x2001814, f"factory.bin length out of range: {len(data)}")
    hdr_len = struct.unpack_from(">I", data, 0)[0]
    require(hdr_len == len(data), f"hdr_len {hdr_len} != file_len {len(data)}")
    require(
        data[0x14:0x18] in (b"\x00\x00\x00\x00", b"\xff\xff\xff\xff")
        and data[0x18:0x1014] == b"\xff" * 0xFFC,
        "unexpected fw-type header",
    )

    # Salted MD5 check
    md5_hdr = data[4:20]
    buf = bytearray(data[4:])
    buf[:16] = SALT
    require(hashlib.md5(buf).digest() == md5_hdr, "salted MD5 mismatch")

    # Parse fwup-ptn table
    fwup_txt = data[0x1014:0x1814].split(b"\x00")[0].decode("ascii")
    fwup = {}
    for line in fwup_txt.splitlines():
        parts = line.split()
        if len(parts) >= 6 and parts[0] == "fwup-ptn":
            fwup[parts[1]] = (0x1014 + int(parts[3], 16), int(parts[5], 16))
    for req in ("partition-table", "soft-version", "support-list", "os-image", "file-system"):
        require(req in fwup, f"missing fwup-ptn {req}")
    require("fs-uboot" not in fwup, "factory.bin must NOT overwrite fs-uboot")

    # Simulate nvrammanager checkSoftVersion (0x4055e0): requires (major, minor) >= flash version
    sv_off, sv_len = fwup["soft-version"]
    sv_payload = data[sv_off + 8 : sv_off + sv_len]
    require(len(sv_payload) >= 12, f"soft-version payload too short: {len(sv_payload)}")
    if sv_payload.startswith(b"soft_ver:"):
        m = re.match(rb"soft_ver:(\d+)\.(\d+)\.", sv_payload)
        require(m is not None, f"unparseable soft_ver text: {sv_payload!r}")
        img_maj, img_min = int(m.group(1)), int(m.group(2))
    else:
        w = struct.unpack_from(">I", sv_payload, 0)[0] & 0x00FFFFFF
        img_maj, img_min = (w >> 16) & 0xFF, (w >> 8) & 0xFF
    require(
        (img_maj, img_min) >= (2, 0),
        f"soft-version {img_maj}.{img_min} < 2.0 "
        "(stock nvrammanager 0x4055e0 requires (major, minor) >= flash version)",
    )

    # Support-list check across all RE300 v1 regional special_id entries
    sl_off, sl_len = fwup["support-list"]
    sl_txt = data[sl_off + 8 : sl_off + sl_len].decode("ascii", errors="replace")
    for sid in EXPECTED_SUPPORT_IDS:
        entry = f"{{product_name:RE300,product_ver:1.0.0,special_id:{sid}}}"
        require(entry in sl_txt, f"support-list missing {entry}")

    # Partition-table check (preserved partitions stay at exact stock offsets)
    pt_off, pt_len = fwup["partition-table"]
    pt_txt = data[pt_off + 4 : pt_off + pt_len].split(b"\x00")[0].decode("ascii")
    pt = {}
    for line in pt_txt.splitlines():
        p = line.split()
        if len(p) >= 6 and p[0] == "partition":
            pt[p[1]] = (int(p[3], 16), int(p[5], 16))
    for k, exp in [
        ("fs-uboot", (0x0, 0x20000)),
        ("partition-table", (0x7C0000, 0x2000)),
        ("default-mac", (0x7C2000, 0x20)),
        ("product-info", (0x7C3100, 0x1000)),
        ("radio", (0x7F0000, 0x10000)),
    ]:
        require(pt.get(k) == exp, f"partition {k} changed: {pt.get(k)} != {exp}")

    require("os-image" in pt and "file-system" in pt, "partition-table missing os-image or file-system")
    os_base, os_sz = pt["os-image"]
    fs_base, fs_sz = pt["file-system"]
    require(os_base == 0x20000, f"unexpected os-image base {hex(os_base)}")
    require(os_base + os_sz <= fs_base, "os-image partition overlaps file-system")
    require(fs_base % 0x10000 == 0, f"file-system base {hex(fs_base)} not 64 KiB aligned")

    os_foff, os_flen = fwup["os-image"]
    fs_foff, fs_flen = fwup["file-system"]
    require(os_flen <= os_sz and fs_flen <= fs_sz, "fwup payload exceeds partition size")
    require(fs_base + fs_flen <= 0x7C0000, "file-system extends past 0x7c0000")

    klen_be, _ = check_tplink_v1_kernel("factory.bin os-image", data[os_foff : os_foff + os_flen])
    require(0x200 + klen_be <= fs_base - 0x20000, "kernel overlaps file-system")

    fs_blob = data[fs_foff : fs_foff + fs_flen]
    require(fs_blob[:4] == b"hsqs", "file-system does not start with hsqs")
    require(fs_blob[-4:] == b"\xde\xad\xc0\xde", "file-system missing 0xdeadc0de JFFS2 marker")
    overlay_free = 0x7C0000 - ((fs_base + fs_flen + 0xFFFF) & ~0xFFFF)
    require(overlay_free >= 1024 * 1024, f"overlay too small: {overlay_free}")

    # Verify SquashFS contents
    with tempfile.TemporaryDirectory() as td:
        sq = os.path.join(td, "root.sqsh")
        with open(sq, "wb") as f:
            f.write(fs_blob)
        root = os.path.join(td, "root")
        # unsquashfs exits non-zero when skipping device nodes as non-root, so validate extracted files directly
        subprocess.run(["unsquashfs", "-no-xattrs", "-d", root, sq], capture_output=True)
        required = [
            "etc/rc.button/reset",
            "etc/board.d/02_network",
            "lib/firmware/mt7628_e2.bin",
            "lib/firmware/mt7662.bin",
            "lib/firmware/mt7662_rom_patch.bin",
            "lib/firmware/regulatory.db",
        ]
        if check_firstboot_wifi:
            required.extend(
                [
                    "usr/sbin/re300-firstboot-setup",
                    "etc/uci-defaults/99-re300-firstboot-wifi",
                    "etc/hotplug.d/ieee80211/99-re300-firstboot-wifi",
                    "etc/rc.local",
                    "lib/upgrade/keep.d/re300-firstboot",
                ]
            )
        for rel in required:
            fp = os.path.join(root, rel)
            require(os.path.exists(fp), f"squashfs missing /{rel}")
            if rel.startswith(("usr/sbin/", "etc/uci-defaults/", "etc/hotplug.d/", "etc/rc.local")):
                require(os.access(fp, os.X_OK), f"/{rel} not executable")
        if check_firstboot_wifi:
            with open(os.path.join(root, "usr/sbin/re300-firstboot-setup"), encoding="utf-8") as f:
                setup_txt = f.read()
            require(
                'band" = "2g"' in setup_txt and "force_link" in setup_txt,
                "re300-firstboot-setup missing band='2g' or force_link logic",
            )
            with open(os.path.join(root, "lib/upgrade/keep.d/re300-firstboot"), encoding="utf-8") as f:
                keep_txt = f.read()
            require(
                "/etc/re300-firstboot-done" in keep_txt,
                "/lib/upgrade/keep.d/re300-firstboot missing /etc/re300-firstboot-done",
            )
        else:
            for forbidden in (
                "usr/sbin/re300-firstboot-setup",
                "etc/uci-defaults/99-re300-firstboot-wifi",
                "etc/hotplug.d/ieee80211/99-re300-firstboot-wifi",
                "lib/upgrade/keep.d/re300-firstboot",
            ):
                require(
                    not os.path.exists(os.path.join(root, forbidden)),
                    f"--no-firstboot-wifi specified, but squashfs contains /{forbidden}",
                )
            rc_local = os.path.join(root, "etc/rc.local")
            if os.path.exists(rc_local):
                with open(rc_local, encoding="utf-8") as f:
                    rc_txt = f.read()
                require(
                    "re300-firstboot-setup" not in rc_txt,
                    "--no-firstboot-wifi specified, but /etc/rc.local invokes re300-firstboot-setup",
                )
        with open(os.path.join(root, "etc/board.d/02_network"), encoding="utf-8") as f:
            net_txt = f.read()
        require("tplink,re300-v1" in net_txt, "etc/board.d/02_network missing tplink,re300-v1")
        # dropbear must be built with Ed25519 (small_flash targets drop it by default)
        with open(os.path.join(root, "usr/sbin/dropbear"), "rb") as f:
            require(b"ssh-ed25519" in f.read(), "dropbear built without Ed25519 (CONFIG_DROPBEAR_ED25519)")
        if check_watchdog:
            for rel in ("usr/sbin/re300-watchdog", "etc/init.d/re300-watchdog"):
                fp = os.path.join(root, rel)
                require(os.path.exists(fp) and os.access(fp, os.X_OK), f"/{rel} missing or not executable")
            require(
                os.path.lexists(os.path.join(root, "etc/rc.d/S99re300-watchdog")),
                "re300-watchdog is not enabled at boot",
            )
        if check_vantage:
            for rel in (
                "usr/share/rpcd/ucode/luci.vantage-pair",
                "usr/libexec/vantage/report",
                "etc/init.d/vantage-collector",
                "www/luci-static/resources/view/vantage/aps.js",
            ):
                require(os.path.exists(os.path.join(root, rel)), f"squashfs missing /{rel} (Vantage)")

    print(
        f"[PASS] factory.bin            len={len(data):,} B md5={md5_hdr.hex()[:12]} "
        f"soft_ver={img_maj}.{img_min} fs_base={hex(fs_base)} overlay_free={overlay_free // 1024} KiB"
    )


def main() -> None:
    default_bin = os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "bin")
    parser = argparse.ArgumentParser(description="Verify built TP-Link RE300 v1 OpenWrt images.")
    parser.add_argument(
        "--no-firstboot-wifi",
        action="store_true",
        help="Skip checks for the optional files/ RE300-Setup first-boot AP overlay",
    )
    parser.add_argument(
        "--no-vantage",
        action="store_true",
        help="Skip checks for the Vantage LuCI theme, dashboard and access-point add-on",
    )
    parser.add_argument(
        "--no-watchdog",
        action="store_true",
        help="Skip checks for the repeater Wi-Fi watchdog",
    )
    parser.add_argument(
        "bindir",
        nargs="?",
        default=default_bin,
        help=f"Directory containing built RE300 v1 .bin images (default: {default_bin})",
    )
    args = parser.parse_args()

    factory = os.path.join(args.bindir, "openwrt-ramips-mt76x8-tplink_re300-v1-squashfs-factory.bin")
    sysup = os.path.join(args.bindir, "openwrt-ramips-mt76x8-tplink_re300-v1-squashfs-sysupgrade.bin")
    initrd = os.path.join(args.bindir, "openwrt-ramips-mt76x8-tplink_re300-v1-initramfs-kernel.bin")

    check_factory(
        factory,
        check_firstboot_wifi=not args.no_firstboot_wifi,
        check_vantage=not args.no_vantage,
        check_watchdog=not args.no_watchdog,
    )

    with open(sysup, "rb") as f:
        su_data = f.read()
    require(len(su_data) <= FW_MAX, f"sysupgrade too large: {len(su_data)} > {FW_MAX}")
    check_tplink_v1_kernel("sysupgrade.bin", su_data)
    require(b"hsqs" in su_data, "sysupgrade missing squashfs")

    with open(initrd, "rb") as f:
        ir_data = f.read()
    check_tplink_v1_kernel("initramfs-kernel.bin", ir_data)

    print("ALL VERIFICATION CHECKS PASSED.")


if __name__ == "__main__":
    main()
