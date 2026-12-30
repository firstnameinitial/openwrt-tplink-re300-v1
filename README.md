# TP-Link RE300 v1 — OpenWrt 25.12

**Flashing custom firmware can brick your device; hardware recovery requires
opening a mains-powered enclosure for UART or SPI flash access. No warranty.**
Independent project, not affiliated with or endorsed by TP-Link or the OpenWrt
Project.

OpenWrt 25.12-SNAPSHOT (`Linux 6.12.122`) target patches, scripted Docker build,
pre-flash image verifier and stock backup/recovery tools for the TP-Link
RE300 v1 AC1200 Mesh Wi-Fi Range Extender (MediaTek MT7628AN + MT7612E,
Ethernet-less). Tested live on three `UK/1.0` units (stock
`1.0.8 Build 20211126`, `U-Boot 1.1.3 Nov 26 2021`).

This project builds on the hardware reverse engineering in
[NullString1/re300](https://github.com/NullString1/re300), which documented the
RE300 v1 hardware, UART console pads, stock flash layout and SPI recovery
workflow. Whereas `NullString1/re300` replaces stock U-Boot via a direct SPI
flash programmer with a custom partition layout, this repository keeps stock
U-Boot untouched so OpenWrt installs directly through the stock web UI
(`tplink-safeloader` `factory.bin` and standard `sysupgrade.bin`) with verified
RE300 v1 LED GPIOs and fixes for stock `nvrammanager` and U-Boot quirks.

## Hardware

| Component | Verified specification |
| --- | --- |
| SoC | MediaTek MT7628AN (2.4 GHz 2T2R) |
| 5 GHz Wi-Fi | MediaTek MT7612E (PCIe `14c3:7662`, 2T2R VHT80) |
| RAM | 128 MiB DDR2 (`121784K/131072K` available) |
| Flash | 8 MiB SPI NOR `EN25QH64A` (JEDEC `1c 70 17`) |
| Ethernet | None |
| UART | 3.3 V `TX/RX/GND` pads on the back of the PCB, `57600 8N1` (pad map at [NullString1/re300](https://github.com/NullString1/re300)) |
| Buttons | Active-low: `reset` GPIO 37, `wps` GPIO 38 |
| LEDs | Active-low: `blue:power` GPIO 40, `blue:wlan2g` GPIO 43 (`phy0tpt`), `blue:wlan5g` GPIO 39 (`phy1tpt`), `red:rssi` GPIO 41, `blue:rssi` GPIO 42 |

LED and button GPIOs were verified against stock `gpiod` disassembly and live
OpenWrt hardware. Four of the five LED GPIOs (`power`, `wlan2g`, `wlan5g` and
`red:rssi`) are permuted relative to `mt7628an_tplink_re305.dtsi`; only
`blue:rssi` on GPIO 42 matches.

## Flash layout

| Partition | Offset | Size | Access | Notes |
| --- | --- | --- | --- | --- |
| `u-boot` | `0x000000` | 128 KiB | RO | Stock MT7628 U-Boot 1.1.3 |
| `firmware` | `0x020000` | 7,808 KiB | RW | `kernel` + SquashFS `rootfs` + ~2.2 MiB JFFS2 `rootfs_data` (~2.0 MiB free) |
| `config` | `0x7c0000` | 192 KiB | RO | `default-mac` at `+0x2008` (2.4 GHz = `base - 1`, 5 GHz = `base - 2`) |
| `radio` | `0x7f0000` | 64 KiB | RO | 2.4 GHz calibration EEPROM at `0x0`, 5 GHz EEPROM at `0x8000` |

## Stock firmware and bootloader quirks

Two undocumented stock traps had to be fixed for reliable web-UI installation
and booting:

1. **`nvrammanager` version check (`0x4055e0`):** stock upgrade validation
   enforces `(img_major, img_minor) >= (flash_major, flash_minor)` and rejects
   `SOFT_VER_DEFAULT` (`0.0.0 < 1.0.8`). Fixed with
   `SOFT_VER_TEXT("soft_ver:2.0.0\n")` in
   `patches/firmware-utils/0001-tplink-safeloader-add-TP-Link-RE300-v1.patch`.
2. **U-Boot `do_bootm` little-endian `kernel_len` bug (`0xbc00b398`):** stock
   MT7628 U-Boot reads `os-image+0x84` (`kernel_len`, written big-endian by
   `mktplinkfw -e`) as little-endian without `ntohl()` and passes it to
   `LzmaDecode`. An LZMA kernel whose byte length is `0x00 B1 B2 00` (a
   multiple of 256) with `B2 < B1` yields a byte-swapped length smaller than
   the kernel and bootloops (`LZMA ERROR 1` -> `do_reset`). Fixed permanently
   by `Build/re300-ensure-uboot-le-klen` in
   `patches/openwrt/0001-ramips-add-support-for-TP-Link-RE300-v1.patch`, which
   appends one zero byte whenever `size % 256 == 0` so U-Boot always sees at
   least 16 MiB while `LzmaDecode` stops cleanly at LZMA EOF.

## Build and verify

Host requirements: Docker (for `./build.sh`), Python 3.9+ and `squashfs-tools`
(`unsquashfs`) for image verification, `openssl` and an OpenSSH client for
backup/setup scripts, plus `flashrom` 1.4 or newer for SPI flash recovery.

Build OpenWrt 25.12 images inside Docker:

```sh
./build.sh
./scripts/re300-verify-image.py ./bin
```

`re300-verify-image.py` checks SafeLoader headers, salted MD5, `nvrammanager`
soft-version rules, support-list entries, preserved partition offsets, the
U-Boot LE `kernel_len` invariant, LZMA decompression, DTB contents, 4 KiB
rootfs magic alignment and SquashFS payload contents before you flash.

### Ethernet-less first-boot overlay (`files/`)

Because the RE300 v1 has no Ethernet port and OpenWrt disables Wi-Fi by
default, `./build.sh` bundles `files/` by default. On first boot,
`re300-firstboot-setup` sets `network.lan.force_link='1'` so `br-lan` binds
`192.168.1.1` without an Ethernet PHY link, locates the 2.4 GHz radio by
`band='2g'` and brings up an open setup AP `RE300-Setup` (channel 6, `HT20`,
OpenWrt world regulatory domain).

It writes `/etc/re300-firstboot-done` (preserved across `sysupgrade` via
`files/lib/upgrade/keep.d/re300-firstboot`) and skips any unit whose wireless
configuration is already customised.

Pass `--no-firstboot-wifi` to both `./build.sh` and
`./scripts/re300-verify-image.py` to build and verify a stock-default OpenWrt
image without the setup AP (for UART console bringup or upstream parity
testing).

### Dropbear Ed25519 and Vantage LuCI

`ramips/mt76x8` is a `small_flash` target, so OpenWrt builds `dropbear`
RSA-only by default. `./build.sh` sets `CONFIG_DROPBEAR_ED25519=y`, so
Ed25519 client keys and host keys work.

`./build.sh` also bundles the [Vantage](https://github.com/anothaDev/luci-theme-vantage)
LuCI theme, dashboard and access-point add-on (`luci-theme-vantage`,
`luci-app-vantage`, `luci-app-vantage-aps`) from the Vantage feed, pinned to
v1.4.1 (`94995f0`; override with `VANTAGE_COMMIT`). With the add-on also on
the main router, an RE300 used as an access point can be paired under
**Network -> Access points** so the router dashboard lists it and its
clients. Pairing uses Ed25519 on both sides, which is why the `dropbear`
change matters. Vantage costs about 0.3 MiB of the JFFS2 `/overlay`
(about 1.7 MiB free on a configured unit instead of about 2.0 MiB).

Pass `--no-vantage` to both `./build.sh` and `./scripts/re300-verify-image.py`
to leave Vantage out. `re300-verify-image.py` always checks that `dropbear`
has Ed25519.

### Backported Wi-Fi driver fixes (`patches/mt76/`)

OpenWrt 25.12 ships `mt76` from 2026-03-19. `./build.sh` adds 28 later upstream
commits for the two radios in this unit (`mt7603` at 2.4 GHz, `mt76x02` /
`mt76x2` at 5 GHz) and the shared code they need, unchanged apart from being
rebased. The ones most relevant to a repeater:

- `mt7603: add dead broadcast recovery`: resets the chip when it stops sending
  beacons and broadcast frames.
- `mt76x02: serialise wcid drop mask updates` and `clear the wcid drop mask for
  all powersave responses`: stop the 5 GHz radio discarding traffic for a
  client that uses power saving.
- `mt76x02: restart mac_work after a channel change`: keeps the 5 GHz
  housekeeping running.

Four more patches are our own. They are submitted upstream as
[openwrt/mt76#1231](https://github.com/openwrt/mt76/pull/1231) but **not merged yet**:

- `0430`: uses the smallest DMA burst size on MT7628. With the driver's
  setting, sustained sending on 2.4 GHz can jam the chip until it is reset
  (last kernel message: `MCU message 08 ... timed out`). The jams come in
  clusters, from dozens in 160 MB to none in gigabytes. With this setting we
  have seen almost none on two RE300 units, but the underlying cause is not
  known.
- `0432`: recognises this jam in about half a second. The driver's own check
  misses it on MT7628. In 10 provoked jams the link was back in about a second
  8 times and in about 5 seconds twice.
- `0429`: resets the chip's packet buffer as well when it stops answering
  commands. In our tests the radio then recovered in seconds, not minutes.
- `0431`: applies the minimum A-MPDU spacing the driver already calculates but
  does not use. It does not affect the jam.

One more patch of our own is submitted upstream as
[openwrt/mt76#1236](https://github.com/openwrt/mt76/pull/1236) but **not merged yet**:

- `0433`: keeps combined frames (A-MSDUs) on 5 GHz at about 3 kB. With the
  driver's default, frames of about 3.4 kB and more jammed the 5 GHz chip under
  heavy two-way traffic, in the worst case every few seconds. With the limit we
  saw no jam in 10 minutes and 1.8 million combined frames of the same load, at
  the same speed.

The build stops if the branch moves to another `mt76` revision. Pass
`--no-mt76-fixes` to build with the stock driver.

### Repeater watchdog (`re300-watchdog`)

A repeater without an Ethernet port cannot be reached once its Wi-Fi stops, so
the image includes a small watchdog. It pings the IPv4 default gateway about
every 8 seconds. After 6 failed checks it saves diagnostics and restarts Wi-Fi;
after 24 it saves them again and reboots. It stays idle until the gateway has
answered once since boot, so an unconfigured unit or a main router that is
switched off does not cause a reboot loop.

It also reboots the unit when the 5 GHz driver has to restart its chip in eight
checks in a row (about a minute), because a jam that survives chip restarts
needs a reboot.

Up to five reports are kept in `/root/re300-watchdog/`, also across
`sysupgrade`. They contain system logs and the MAC addresses of connected
devices, so check them before sharing. Turn it off with
`/etc/init.d/re300-watchdog disable`, or build with `--no-watchdog` (and pass
the same option to `re300-verify-image.py`).

## Backup stock flash and install

Back up the unit's full stock flash before flashing OpenWrt. Calibration data
(`radio`) and MAC/product partitions (`config`) are unique to each device.

1. Connect to the stock RE300 (`192.168.0.254`), open
   **Settings -> System Tools -> Backup & Restore -> Backup** and save
   `config.bin`.
2. Patch SSH into `config.bin`, restore `config-ssh.bin` in the stock web UI
   and dump all `/dev/mtd*` partitions:
   ```sh
   ./scripts/re300-backup-stock.sh ./config.bin
   ```
   Freshly factory-reset stock `1.0.8` ships with 0-byte
   `/etc/dropbear/dropbear_*_host_key` files, so `dropbear` runs `dropbearkey`
   in the background for 30–90 s before opening port 22. The script waits up to
   120 s for port 22 automatically.
3. Verify the freshly built firmware images:
   ```sh
   ./scripts/re300-verify-image.py ./bin
   ```
4. Upload `bin/openwrt-ramips-mt76x8-tplink_re300-v1-squashfs-factory.bin` in
   the stock web UI (**Settings -> System Tools -> Firmware Upgrade**). First
   boot takes ~2–3 min while JFFS2 formats `/overlay`.
5. Join `RE300-Setup`, run the first-boot check and set a root password:
   ```sh
   ./scripts/re300-firstboot-verify.sh
   ```
6. Set your country code and replace `RE300-Setup` with encrypted Wi-Fi over SSH
   or LuCI (`http://192.168.1.1`).

Subsequent upgrades use
`bin/openwrt-ramips-mt76x8-tplink_re300-v1-squashfs-sysupgrade.bin` via LuCI or
`sysupgrade`.

## SPI flash recovery (unbricking)

- **Mains hazard:** unplug the unit before opening the case. Exposed
  high-voltage primary mains circuitry occupies the left third of the PCB face.
- **3.3 V flash:** the `EN25QH64A` SPI NOR chip is 3.3 V (`2.7–3.6 V`). Do not
  use a 1.8 V adapter.
- **CH341A/B voltage caveat:** many black-PCB CH341A/B programmers drive 5 V on
  the SPI I/O lines unless modified for 3.3 V; verify I/O voltage before
  clipping onto the chip.
- **Bus contention:** back-powering the MT7628AN through the SOIC-8 clip can
  hold the SPI bus (`flashrom` reads `0xff` / `0xffff` or fails to probe).
  Halting the SoC by bridging two adjacent pads of crystal `Y2` resolves bus
  contention if needed.
- **Flash only the `firmware` region (`0x020000:0x7bffff`):** synthesize an
  8 MiB image from the unit's own `mtd0` dump and a verified `factory.bin`, then
  write only `firmware` (`flashrom` 1.4+) so `u-boot`, MAC and `radio`
  calibration stay untouched:
  ```sh
  ./scripts/re300-make-full8m.py backups/stock/mtd0-*.bin \
    bin/openwrt-ramips-mt76x8-tplink_re300-v1-squashfs-factory.bin full8m.bin
  printf '0x020000:0x7bffff firmware\n' > re300.layout
  flashrom -p ch341a_spi -c EN25QH64A --layout re300.layout --image firmware -w full8m.bin
  ```

## Licence

Scripts, build tooling and the first-boot overlay are licensed under
`GPL-2.0-or-later` (`LICENSE`). The OpenWrt target patch is `GPL-2.0-only` for
`mt76x8.mk` and `02_network` and `GPL-2.0-or-later OR MIT` (`LICENSES/MIT`) for
the DTS; the `tplink-safeloader` patch is `BSD-2-Clause`
(`LICENSES/BSD-2-Clause`). See [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
