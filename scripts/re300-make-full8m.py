#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""
Synthesize an exact 8 MiB SPI NOR image (full8m.bin) for direct
SPI programmer + SOIC-8 clip flashing, combining:
  - Device's own stock fs-uboot (0x0..0x20000)
  - Verified OpenWrt factory.bin os-image (0x20000..) and file-system (fs_base..)
  - 0xFF erased JFFS2 overlay space up to 0x7c0000
  - Device's own config/default-mac/pin/product-info/profile/radio (0x7c0000..0x800000)
    with partition-table (0x7c0000) and soft-version (0x7c4200) updated just as
    nvrammanager does.
"""
import hashlib
import struct
import sys

FLASH_SIZE = 0x800000
SALT = bytes.fromhex("7a2b15ed9b98596de504ab44ac2a9f4e")


def require(cond: bool, msg: str) -> None:
    if not cond:
        raise RuntimeError(msg)


def main() -> None:
    if len(sys.argv) != 4:
        print(
            "Usage: re300-make-full8m.py <stock-mtd0-8m.bin> <factory.bin> <out-full8m.bin>",
            file=sys.stderr,
        )
        sys.exit(2)
    stock_path, factory_path, out_path = sys.argv[1], sys.argv[2], sys.argv[3]

    with open(stock_path, "rb") as f:
        stock = f.read()
    with open(factory_path, "rb") as f:
        factory = f.read()
    require(len(stock) == FLASH_SIZE, f"stock dump must be 8 MiB, got {len(stock)}")
    require(0x1814 <= len(factory) <= 0x2001814, f"factory.bin length out of range: {len(factory)}")
    hdr_len = struct.unpack_from(">I", factory, 0)[0]
    require(hdr_len == len(factory), f"factory.bin hdr_len {hdr_len} != file_len {len(factory)}")
    md5_hdr = factory[4:20]
    md5_buf = bytearray(factory[4:])
    md5_buf[:16] = SALT
    require(hashlib.md5(md5_buf).digest() == md5_hdr, "factory.bin salted MD5 mismatch")

    # Parse fwup-ptn table from factory.bin
    fwup_txt = factory[0x1014:0x1814].split(b"\x00")[0].decode("ascii")
    fwup = {}
    for line in fwup_txt.splitlines():
        p = line.split()
        if len(p) >= 6 and p[0] == "fwup-ptn":
            fwup[p[1]] = (0x1014 + int(p[3], 16), int(p[5], 16))

    pt_off, pt_len = fwup["partition-table"]
    pt_txt = factory[pt_off + 4 : pt_off + pt_len].split(b"\x00")[0].decode("ascii")
    pt = {}
    for line in pt_txt.splitlines():
        p = line.split()
        if len(p) >= 6 and p[0] == "partition":
            pt[p[1]] = (int(p[3], 16), int(p[5], 16))

    os_base, os_sz = pt["os-image"]
    fs_base, fs_sz = pt["file-system"]
    require(
        os_base == 0x20000 and fs_base % 0x10000 == 0,
        f"unexpected os_base={hex(os_base)} or unaligned fs_base={hex(fs_base)}",
    )

    os_foff, os_flen = fwup["os-image"]
    fs_foff, fs_flen = fwup["file-system"]
    sv_foff, sv_flen = fwup["soft-version"]

    require(
        os_flen <= os_sz and os_base + os_flen <= fs_base,
        f"os-image ({os_flen} B at {hex(os_base)}) overlaps file-system ({hex(fs_base)})",
    )
    require(
        fs_flen <= fs_sz and fs_base + fs_flen <= 0x7C0000,
        f"file-system ({fs_flen} B at {hex(fs_base)}) exceeds 0x7c0000",
    )

    out = bytearray(stock)
    # Wipe entire firmware region 0x20000..0x7c0000 to 0xFF (clean erased NOR / JFFS2)
    out[0x20000:0x7C0000] = b"\xff" * (0x7C0000 - 0x20000)
    # Write os-image and file-system
    out[os_base : os_base + os_flen] = factory[os_foff : os_foff + os_flen]
    out[fs_base : fs_base + fs_flen] = factory[fs_foff : fs_foff + fs_flen]

    # Update partition-table at 0x7c0000 (8-byte flash header: >II len, 0)
    pt_body = factory[pt_off : pt_off + pt_len].rstrip(b"\x00\xff")
    pt_flash = struct.pack(">II", len(pt_body), 0) + pt_body
    require(len(pt_flash) <= 0x2000, f"partition-table too large: {len(pt_flash)}")
    out[0x7C0000:0x7C2000] = pt_flash + b"\xff" * (0x2000 - len(pt_flash))

    # Update soft-version at 0x7c4200
    sv_blob = factory[sv_foff : sv_foff + sv_flen]
    require(len(sv_blob) <= 0x1000, f"soft-version too large: {len(sv_blob)}")
    out[0x7C4200:0x7C5200] = sv_blob + b"\xff" * (0x1000 - len(sv_blob))

    # Sanity invariants: u-boot, default-mac, pin, product-info and radio untouched
    require(len(out) == FLASH_SIZE, f"output image size {len(out)} != {FLASH_SIZE}")
    require(bytes(out[0x0:0x20000]) == stock[0x0:0x20000], "fs-uboot modified!")
    require(bytes(out[0x7C2000:0x7C4200]) == stock[0x7C2000:0x7C4200], "mac/pin/product-info modified!")
    require(bytes(out[0x7F0000:0x800000]) == stock[0x7F0000:0x800000], "radio calibration modified!")
    require(bytes(out[fs_base : fs_base + 4]) == b"hsqs", "file-system missing hsqs magic")

    with open(out_path, "wb") as f:
        f.write(out)
    print(f"Wrote {out_path} ({len(out):,} B) sha256={hashlib.sha256(out).hexdigest()}")
    print("  fs-uboot:    0x000000..0x020000 (preserved byte-for-byte)")
    print(f"  os-image:    {hex(os_base)}..{hex(os_base + os_flen)} ({os_flen:,} B)")
    print(f"  file-system: {hex(fs_base)}..{hex(fs_base + fs_flen)} ({fs_flen:,} B)")
    print("  config+mac:  0x7c2000..0x7c4200 (preserved byte-for-byte)")
    print("  radio cal:   0x7f0000..0x800000 (preserved byte-for-byte)")


if __name__ == "__main__":
    main()
