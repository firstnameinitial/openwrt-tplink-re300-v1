# Source and third-party notices

Repository scripts, build tooling and the first-boot overlay (`build.sh`,
`scripts/*` and `files/*`) are licensed under `GPL-2.0-or-later` (`LICENSE`).

Upstream patches follow the licence of their target trees:

- `patches/openwrt/0001-ramips-add-support-for-TP-Link-RE300-v1.patch`:
  `mt76x8.mk` and `02_network` changes are licensed under `GPL-2.0-only`
  (`LICENSE`) to match OpenWrt `COPYING`; the new device tree
  `mt7628an_tplink_re300-v1.dts` derives from OpenWrt's
  `mt7628an_tplink_re305-v3.dts` and is dual-licensed
  `GPL-2.0-or-later OR MIT` (`LICENSE`, `LICENSES/MIT`) to match upstream
  Linux and OpenWrt.
- `patches/firmware-utils/0001-tplink-safeloader-add-TP-Link-RE300-v1.patch` is
  licensed under `BSD-2-Clause` (`LICENSES/BSD-2-Clause`) to match OpenWrt
  `firmware-utils` (`src/tplink-safeloader.c`,
  `Copyright (c) 2014, Matthias Schiffer <mschiffer@universe-factory.net>`).
- `patches/mt76/0401` to `0428` are upstream commits from
  [openwrt/mt76](https://github.com/openwrt/mt76), with their original authors
  and sign-offs, under the licence stated in each source file they change
  (mostly `BSD-3-Clause-Clear`).
- `patches/mt76/0429` to `0433` are this project's own changes to `mt76`, not
  merged upstream yet, under the licence of the file they change (`BSD-3-Clause-Clear`).

OpenWrt, Linux 6.12 LTS, `firmware-utils`, `mt76` wireless firmware and
userland packages are fetched from upstream during the image build and retain
their own licences.

No vendor firmware, bootloader, radio calibration EEPROM, flash dump or
third-party photographs are distributed in this repository.

Interoperability parameters retained in helper scripts and documentation — the
static AES-256-CBC key and IV for stock `config.bin`
(`scripts/re300-config-ssh.py`), the UART pad location reference (`README.md`)
and the TP-Link SafeLoader MD5 salt (`scripts/re300-verify-image.py` and
`scripts/re300-make-full8m.py`) — are publicly documented parameters from
[NullString1/re300](https://github.com/NullString1/re300)
(`Copyright (c) 2025 NullString1`, MIT, see `LICENSES/MIT`) and OpenWrt
`firmware-utils`, not vendor firmware payloads.

Independent project, not affiliated with or endorsed by TP-Link Technologies
Co., Ltd. or the OpenWrt Project.
