#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""
Decrypt, enable SSH or re-encrypt TP-Link RE300 v1 stock config.bin.
Uses the static AES-256-CBC key and IV from stock /usr/lib/lua/luci/model/crypto.lua
(documented by https://github.com/NullString1/re300).

Usage:
  ./re300-config-ssh.py decrypt config.bin config.xml
  ./re300-config-ssh.py enable-ssh config.bin config-ssh.bin
"""
import hashlib
import re
import subprocess
import sys
import xml.etree.ElementTree as ET
import zlib

KEY_HEX = "2EB38F7EC41D4B8E1422805BCD5F740BC3B95BE163E39D67579EB344427F7836"
IV_HEX = "360028C9064242F81074F4C127D299F6"
MODEL_MD5 = hashlib.md5(b"RE300").digest()


def aes_cbc(data: bytes, decrypt: bool) -> bytes:
    cmd = ["openssl", "enc", "-aes-256-cbc", "-K", KEY_HEX, "-iv", IV_HEX]
    if decrypt:
        cmd.extend(["-d", "-nopad"])
    proc = subprocess.run(cmd, input=data, capture_output=True, check=True)
    return proc.stdout


def decrypt_config(raw: bytes) -> bytes:
    layer1 = zlib.decompress(aes_cbc(raw, decrypt=True))
    if layer1[:16] != MODEL_MD5:
        print(
            f"Warning: inner MD5 {layer1[:16].hex()} != md5('RE300') {MODEL_MD5.hex()}",
            file=sys.stderr,
        )
    return zlib.decompress(aes_cbc(layer1[16:], decrypt=True))


def encrypt_config(xml_bytes: bytes) -> bytes:
    inner = MODEL_MD5 + aes_cbc(zlib.compress(xml_bytes), decrypt=False)
    return aes_cbc(zlib.compress(inner), decrypt=False)


def inject_remote_ssh(xml_text: str) -> str:
    # Target the real <dropbear>\n<dropbear>...</dropbear>\n</dropbear> config block,
    # not <luci><extern name="flash_keep"><dropbear>/etc/dropbear/</dropbear>.
    pattern = re.compile(
        r"(<dropbear>\s*<dropbear(?:\s+[^>]*)?>)(.*?)(</dropbear>\s*</dropbear>)",
        re.DOTALL,
    )
    m = pattern.search(xml_text)
    if not m:
        raise RuntimeError(
            "Could not find <dropbear><dropbear>...</dropbear></dropbear> section in decrypted config.xml"
        )

    head, body, tail = m.group(1), m.group(2), m.group(3)
    if "<RemoteSSH>on</RemoteSSH>" in body:
        new_body = body
    elif "<RemoteSSH>off</RemoteSSH>" in body:
        new_body = body.replace("<RemoteSSH>off</RemoteSSH>", "<RemoteSSH>on</RemoteSSH>", 1)
    else:
        sep = "" if body.endswith("\n") else "\n"
        new_body = f"{body}{sep}<RemoteSSH>on</RemoteSSH>\n"

    patched = xml_text[: m.start()] + head + new_body + tail + xml_text[m.end() :]
    # Validate XML well-formedness so TP-Link xmlToFile cannot choke mid-restore
    ET.fromstring(patched.encode("utf-8"))
    return patched


def main() -> None:
    if len(sys.argv) != 4 or sys.argv[1] not in ("decrypt", "enable-ssh"):
        print(__doc__.strip(), file=sys.stderr)
        sys.exit(2)
    mode, src, dst = sys.argv[1], sys.argv[2], sys.argv[3]
    with open(src, "rb") as f:
        raw = f.read()
    xml_bytes = decrypt_config(raw)
    if mode == "decrypt":
        with open(dst, "wb") as f:
            f.write(xml_bytes)
        print(f"Decrypted {len(raw)} -> {len(xml_bytes)} bytes to {dst}")
        return
    xml_text = xml_bytes.decode("utf-8")
    patched = inject_remote_ssh(xml_text)
    out = encrypt_config(patched.encode("utf-8"))
    # Round-trip self-check
    if "<RemoteSSH>on</RemoteSSH>" not in decrypt_config(out).decode("utf-8"):
        raise RuntimeError("Round-trip verification failed: <RemoteSSH>on</RemoteSSH> missing")
    with open(dst, "wb") as f:
        f.write(out)
    print(f"Wrote SSH-enabled config ({len(out)} bytes) to {dst} (round-trip verified)")


if __name__ == "__main__":
    main()
