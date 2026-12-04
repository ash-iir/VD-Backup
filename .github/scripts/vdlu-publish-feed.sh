#!/bin/sh
# ======================================================================
#  VD BACKUP  ::  root backup & restore, no grant prompt
#  Full app/data backup & restore as root: KernelSU/APatch/Magisk WebUI.
#
#  Copyright (C) 2026  VD171
#  SPDX-License-Identifier: AGPL-3.0-or-later
#
#  Free software under the GNU AGPL v3 or later. NETWORK COPYLEFT: run a
#  modified version, even as a service, and you MUST offer its source.
# ======================================================================
#
# vdlu-publish-feed.sh <shipped_tree> <feed_dir> <version-name> <versionCode>
# Fork feed publisher (ash-iir/VD-Backup): packs the SHIPPED module tree into a VDLU feed, signs the
# manifest in CI with the fork key, merges it into <feed_dir> (the previous feed, i.e. the vdlu-feed
# branch contents), archives the signed manifest, prunes orphan blobs and runs the post-prune sanity
# check. Mirrors module/vdlu/RELEASE.md step for step, with the producer tools vendored keyless in
# .github/scripts (vdlu-pack, vdlu-sign, vdlu-gc: byte-identical VDLiveUpdate producer copies).
# Env: VDLU_SIGNING_KEY (ed25519 private key PEM, from the Actions secret), VDLU_KEY_ID (default
# ash-2026). The key only ever touches a 0600 temp file that is shredded on exit.
set -eu

tree="${1:?usage: vdlu-publish-feed.sh <shipped_tree> <feed_dir> <version-name> <versionCode>}"
feed="${2:?feed dir}"
ver="${3:?version name}"
code="${4:?versionCode}"
kid="${VDLU_KEY_ID:-ash-2026}"
here="$(cd "$(dirname "$0")" && pwd)"
case "$code" in ''|*[!0-9]*) echo "vdlu-publish-feed: versionCode must be numeric: $code" >&2; exit 2 ;; esac
[ -n "${VDLU_SIGNING_KEY:-}" ] || { echo "vdlu-publish-feed: VDLU_SIGNING_KEY is empty" >&2; exit 2; }
pub="$tree/vdlu/keyring/$kid.pub"
[ -f "$pub" ] || { echo "vdlu-publish-feed: shipped keyring has no $kid.pub" >&2; exit 2; }

work="$(mktemp -d)"
trap 'if [ -f "$work/k.pem" ]; then shred -u "$work/k.pem" 2>/dev/null || rm -f "$work/k.pem"; fi; rm -rf "$work"' EXIT INT TERM
mkdir -p "$feed"

# hardened devices refuse a manifest older than the installed one: never publish backwards.
prev=""
if [ -f "$feed/manifest.json" ]; then
  prev="$feed/manifest.json"
  pv="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["version"])' "$prev")"
  [ "$code" -ge "$pv" ] || { echo "vdlu-publish-feed: feed head $pv is newer than $code, refusing" >&2; exit 1; }
fi

# 1. pack (keyless), --prev computes delete[]
python3 "$here/vdlu-pack" "$tree" "$work/out" vdbackup "$code" --version-name "$ver" --channel stable \
  ${prev:+--prev "$prev"}

# 2. sign in place (ed25519 over the sha256 hex of the sig-stripped canonical form)
( umask 077; printf '%s\n' "$VDLU_SIGNING_KEY" > "$work/k.pem" )
sh "$here/vdlu-sign" "$work/out/manifest.json" "$work/k.pem" "$kid"
shred -u "$work/k.pem" 2>/dev/null || rm -f "$work/k.pem"

# 3. verify with the SHIPPED raw pubkey, same canonicalization as module/vdlu/vdlu-verify
c="$(cat "$work/out/manifest.json")"
pre=${c%%\"sig\":\"*}; rest=${c#*\"sig\":\"}; sig=${rest%%\"*}; tail=${rest#*\",}
printf '%s%s' "$pre" "$tail" | sha256sum | cut -d' ' -f1 | tr -d '\n' > "$work/msg"
printf '%s' "$sig" | base64 -d > "$work/sig.bin"
{ printf '\060\052\060\005\006\003\053\145\160\003\041\000'; cat "$pub"; } > "$work/pub.der"   # ed25519 SPKI prefix + raw key
openssl pkey -pubin -inform DER -in "$work/pub.der" -out "$work/pub.pem"
openssl pkeyutl -verify -pubin -inkey "$work/pub.pem" -rawin -in "$work/msg" -sigfile "$work/sig.bin" \
  || { echo "vdlu-publish-feed: signature does NOT verify against the shipped keyring" >&2; exit 1; }

# 4. merge into the feed (blobs are content-addressed: never overwrite), archive the signed manifest
mkdir -p "$feed/blobs" "$feed/manifests"
for b in "$work/out/blobs"/*; do [ -e "$b" ] || continue; [ -e "$feed/blobs/${b##*/}" ] || cp "$b" "$feed/blobs/"; done
cp "$work/out/manifest.json" "$feed/manifest.json"
cp "$work/out/manifest.json" "$feed/manifests/$code.json"

# 5. retention (REQUIRED every release) + post-prune sanity
python3 "$here/vdlu-gc" "$feed" --keep-last 3 --apply
python3 - "$feed" <<'PY'
import json, os, sys
feed = sys.argv[1]
m = json.load(open(os.path.join(feed, "manifest.json")))
refs = {f["sha256"] for f in m.get("files", []) if f.get("sha256")}
have = {os.path.splitext(b)[0] for b in os.listdir(os.path.join(feed, "blobs"))}
missing = refs - have
print("refs=%d present=%d missing=%d" % (len(refs), len(refs) - len(missing), len(missing)))
sys.exit(1 if missing else 0)
PY
touch "$feed/.nojekyll"
echo "vdlu-publish-feed: $ver ($code) signed key_id=$kid -> $feed"
