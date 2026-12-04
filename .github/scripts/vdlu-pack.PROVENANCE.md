<!--
  ======================================================================
   VD BACKUP  ::  root backup & restore, no grant prompt
   Full app/data backup & restore as root: KernelSU/APatch/Magisk WebUI.

   Copyright (C) 2026  VD171
   SPDX-License-Identifier: AGPL-3.0-or-later

   Free software under the GNU AGPL v3 or later. NETWORK COPYLEFT: run a
   modified version, even as a service, and you MUST offer its source.

   Site           : https://vd171.ru
   Site           : https://vd.priv8.ru
   Source         : https://github.com/VD171/VD-Backup
   GitHub         : @VD171 https://github.com/VD171
   XDA-Developers : @VD171 https://xdaforums.com/m/vd171.4699873/
   XDA thread     : https://xdaforums.com/t/VD-Backup.4807267/
   Telegram       : @VD_Priv8 https://t.me/VD_Priv8
   Channel        : @Priv8_VD https://t.me/Priv8_VD
   Discord        : @VD.Priv8 https://discord.com/users/1296831918989639721
   E-mail         : vd.priv8@pm.me
  ======================================================================
-->

# vdlu-pack (vendored, keyless)

Byte-identical copy of the canonical [VDLiveUpdate](https://github.com/VD171/VDLiveUpdate) (VDLU) producer `vdlu-pack`, vendored so the
github CI can generate per-variant `vdlu/baseline.json` (the install "from:0" seed)
**without any private key**, `vdlu-pack` only hashes + gzips, it never signs.

- Source   : VD/Sources/VDLiveUpdate/producer/vdlu-pack
- Commit    : 08dfab4f5f554621ca8442f3eeec66f5f523ccc7
- sha256    : be873f9a4064750b54ff4cd30bcea820f475ae1dde692f1a7192cff7266f4e00
- Stdlib-only (argparse, hashlib, json, os, shutil, subprocess, sys), no local imports.

The signed FEED (for the Pages site) is still produced + signed on the release
operator's machine with the private key, only the keyless baseline runs in CI.
Resync this file (and the sha above) whenever the canonical `vdlu-pack` changes.


## vdlu-sign / vdlu-gc (vendored for the fork's CI feed)

Byte-identical copies of the canonical VDLiveUpdate producer tools, used only by
`.github/scripts/vdlu-publish-feed.sh` in the fork-only `feed` job (the signing key comes from the
Actions secret `VDLU_SIGNING_KEY`, never from the repo).

- Source    : https://github.com/VD171/VDLiveUpdate producer/vdlu-sign, producer/vdlu-gc
- Commit    : 1737c8e4a45989e33c08853485b394a2919c28e9
- vdlu-sign : de9df7096dfbf5a07ecbf75c2ab46b5d9bf84160ba4a110183f4d9e0171b12bc
- vdlu-gc   : 9868df7e39e8d4ee6a88ebdd2ca291a3fa3e8e605eeacb27bf47f326650bb6b1

generated with Claude
