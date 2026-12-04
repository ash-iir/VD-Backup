#!/bin/sh
# End-to-end smoke test of tginc.sh against the mock store. Run from the repo root:
#   sh tools/tests/tginc/smoke.sh        (dash/bash/busybox sh/mksh)
set -u
T="$(mktemp -d)"; export T; TGI_ENV_SELF="tools/tests/tginc/env.sh"
. tools/tests/tginc/env.sh
fail() { echo "FAIL: $*"; echo "--- audit"; cat "$T/audit.log" 2>/dev/null; exit 1; }
ok() { echo "ok: $*"; }
mkapp() {   # <dest>; builds a fake Full backup dir from $T/live
  rm -rf "$1"; mkdir -p "$1"
  tar -C "$T/live" -c -f - data | zstd -q -10 > "$1/data.tar.zst"
  tar -C "$T/live" -c -f - media | zstd -q -10 > "$1/media.tar.zst"
  zstd -q -19 -c "$T/live/base.apk" > "$1/base.apk.zst"
  jq -n --arg a "$(sha256sum "$1/data.tar.zst" | cut -d' ' -f1)" --arg b "$(sha256sum "$1/media.tar.zst" | cut -d' ' -f1)" \
    '{package:{name:"com.example.chat"},items:[{type:"data",archive:"data.tar.zst",compression:"zstd:10",encryption:"none",sha256:$a},
                                                {type:"media",archive:"media.tar.zst",compression:"zstd:10",encryption:"none",sha256:$b}]}' > "$1/manifest.json"
  sha256sum "$1/manifest.json" | cut -d' ' -f1 > "$1/manifest.json.sha256"
}
uploaded() { cat "$MOCK_STORE"/obj/* 2>/dev/null | wc -c; }
mkdir -p "$T/live/data/databases" "$T/live/data/shared_prefs" "$T/live/media/Media"
head -c 6291456 /dev/urandom > "$T/live/data/databases/msgstore.db"
echo '<map><int name="x" value="1"/></map>' > "$T/live/data/shared_prefs/p.xml"
i=1; while [ $i -le 20 ]; do head -c $((200000 + i * 1000)) /dev/urandom > "$T/live/media/Media/IMG_$i.jpg"; i=$((i+1)); done
head -c 3000000 /dev/urandom > "$T/live/base.apk"
ln -s Media/IMG_1.jpg "$T/live/media/link.jpg"

mkapp "$T/b1"
tgi_backup "$T/b1" "com.example.chat__20261201T000000Z_1.vdbi.tar" || fail "backup 1"
U1="$(uploaded)"; ok "backup 1 uploaded $U1 bytes (raw backup $(du -cb "$T/b1"/* | tail -1 | cut -f1))"

# day 2: 3 new photos, 5 DB pages changed, prefs changed
i=21; while [ $i -le 23 ]; do head -c 250000 /dev/urandom > "$T/live/media/Media/IMG_$i.jpg"; i=$((i+1)); done
for off in 10 400 800 1200 1500; do head -c 4096 /dev/urandom | dd of="$T/live/data/databases/msgstore.db" bs=4096 seek=$off conv=notrunc 2>/dev/null; done
echo '<map><int name="x" value="2"/></map>' > "$T/live/data/shared_prefs/p.xml"
mkapp "$T/b2"
tgi_backup "$T/b2" "com.example.chat__20261202T000000Z_1.vdbi.tar" || fail "backup 2"
U2="$(uploaded)"; D=$((U2 - U1)); ok "backup 2 uploaded $D new bytes"
[ "$D" -lt 8000000 ] || fail "backup 2 not incremental ($D bytes)"

# restore both, byte-compare every file
snapid() { grep "	$1	" "$MOCK_STORE/idx" | cut -f1; }
for n in 1 2; do
  nm="com.example.chat__2026120${n}T000000Z_1.vdbi.tar"; id="$(snapid "$nm")"
  cp "$MOCK_STORE/obj/$id" "$T/snap$n"; OPID="r$n"
  tgi_restore "$T/snap$n" "$T/r$n" || fail "restore $n"
  for f in "$T/b$n"/*; do cmp -s "$f" "$T/r$n/$(basename "$f")" || fail "restore $n differs: $(basename "$f")"; done
  ok "restore $n byte-identical"
done

# index loss (new phone): index rebuilt from snapshot maps, nothing re-uploaded
rm -rf "$TG_STATE/inc"; U2="$(uploaded)"
mkapp "$T/b3"; tgi_backup "$T/b3" "com.example.chat__20261203T000000Z_1.vdbi.tar" || fail "backup 3"
D=$(( $(uploaded) - U2 )); ok "backup 3 after index loss uploaded $D bytes"
[ "$D" -lt 2000000 ] || fail "index rebuild did not dedup ($D bytes)"

# split packs + split snapshot (parts smaller than a pack) still restore; a dotfile survives
TG_PART_MB=1; TG_PAR=2
head -c 3000000 /dev/urandom > "$T/live/media/Media/BIG.mp4"
mkapp "$T/b3s"; echo hidden > "$T/b3s/.note"
tgi_backup "$T/b3s" "com.example.chat__20261203T120000Z_1.vdbi.tar" || fail "backup split"
grep -q 'vdbp.tar.zst.part' "$MOCK_STORE/idx" || fail "no split pack was made"
ids="$(grep 'com.example.chat__20261203T120000Z_1.vdbi.tar' "$MOCK_STORE/idx" | cut -f1 | tr '\n' ',' | sed 's/,$//')"
OPID=rs; tgi_get "$ids" "$T/snap3s" || fail "get split snapshot"
tgi_restore "$T/snap3s" "$T/r3s" || fail "restore split"
for f in "$T/b3s"/* "$T/b3s/.note"; do cmp -s "$f" "$T/r3s/$(basename "$f")" || fail "split restore differs $(basename "$f")"; done
ok "split packs + dotfile restore"
TG_PART_MB=256; TG_PAR=3

# a codec smuggled into a snapshot is refused
mkdir -p "$T/evil"; ( cd "$T/evil" && "$ZSTD" -dqc "$T/snap1" | tar -xf - )
sed -i '1s/ zstd:10$/ zstd:-filelist=\/etc\/passwd/' "$T/evil/r/data.tar.zst.r"
( cd "$T/evil" && tar -cf - . | "$ZSTD" -q > "$T/evil.snap" )
OPID=re; tgi_restore "$T/evil.snap" "$T/revil" && fail "bad codec accepted"
ok "bad codec refused"

# retention keep=1 + GC: only the newest snapshot stays and it still restores
echo '{"tg_inc_keep":1,"tg_inc_gc_grace_s":0}' > "$T/config.json"
mkapp "$T/b4"; tgi_backup "$T/b4" "com.example.chat__20261204T000000Z_1.vdbi.tar" || fail "backup 4"
n="$(grep -c 'vdbi.tar' "$MOCK_STORE/idx")"; [ "$n" = 1 ] || fail "retention left $n snapshots"
id="$(snapid com.example.chat__20261204T000000Z_1.vdbi.tar)"; cp "$MOCK_STORE/obj/$id" "$T/snap4"
OPID=r4; tgi_restore "$T/snap4" "$T/r4" || fail "restore 4 after gc"
for f in "$T/b4"/*; do cmp -s "$f" "$T/r4/$(basename "$f")" || fail "restore 4 differs $(basename "$f")"; done
ok "retention+gc ok, store now $(uploaded) bytes"
rm -rf "$T"; echo PASS
