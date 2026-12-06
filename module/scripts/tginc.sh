# shellcheck shell=sh
# ======================================================================
#  VD BACKUP  ::  incremental Telegram backups (content-addressed)
#  SPDX-License-Identifier: AGPL-3.0-or-later
#  Sourced by worker.sh (needs: TAR ZSTD JQ STATE OPID TG_STATE TG_PART_MB DPATH tg_cmd tg_ok tg_upload
#  tg_par_run cfg audit comp). Not executed on its own.
# ======================================================================
#
# Why: a Full backup on Telegram used to upload the whole app (one <pkg>__<ts>_<vc>.vdb.tar)
# every time, so a 9 GB app re-sent 9 GB a day. Here only data the channel does not hold yet is
# uploaded; everything else is referenced.
#
# How (format "vdbi1"):
#  * Every file of the finished backup dir is cut into segments.
#      - a tar archive (.tar / .tar.zst / .tar.gz / .tar.lz4, not .age) is decompressed and split
#        at member boundaries (GNU tar -tvR block numbers): tar headers and small members become
#        "literal" bytes kept inside the snapshot; each larger member's data is cut into fixed
#        CHUNK-sized pieces. Fixed-size chunks suit app data: media never changes once written and
#        SQLite updates pages in place at fixed offsets, so unchanged regions hash the same.
#      - any other file (APK .zst, .age archives, manifest) is chunked as stored (small = literal).
#  * A chunk is named by its sha256. Chunks the channel does not hold yet are packed into
#    <=PACK_MB tar.zst files (vdbp_*.vdbp.tar.zst), one Telegram message each (fewer messages =
#    no FLOOD_WAIT storms). A local index (inc/chunks.tsv) maps chunk -> pack message id(s).
#  * The snapshot <pkg>__<ts>_<vc>.vdbi.tar (a zstd-compressed tar despite the name) carries one
#    recipe per file, the literal bytes, map.tsv (every chunk it uses -> pack ids) and meta.json.
#    Every snapshot is complete on its own: restore = this snapshot + the packs its map names.
#    There is no delta chain, so one lost snapshot never breaks another.
#  * The index is only a cache. Each run drops entries whose packs are gone from the channel and,
#    if it ends up empty (new phone, reset, other channel), rebuilds it from the snapshots' maps.
#  * GC: packs no live snapshot references are deleted (this also cleans up after a snapshot is
#    deleted from the UI). .tg_inc_keep N>0 also keeps only the newest N snapshots per app.
#    GC deletes nothing when any snapshot's map can not be read.
#  * Restore rebuilds every file byte-for-byte (sha256 of the uncompressed stream is checked) and
#    re-compresses tar archives with the manifest's codec. When the codec output differs from the
#    original bytes, the plaintext manifest's sha256/stored_bytes are updated for that archive.
#
# Limits (v1): archives encrypted with age are random per run and get no dedup (still correct);
# folder backups keep the old single-archive format.
#
# Numbers: mksh arithmetic is 32-bit, so byte offsets never go through $((...)); all offset math
# is done in jq, and tar regions are addressed in 512-byte blocks (dd bs=512), which fit.

TGI_FMT=vdbi1
TGI_DIR="$TG_STATE/inc"
TGI_IDX="$TGI_DIR/chunks.tsv"     # "<sha256> <ids>;" per line (ids = "id" or "id1,id2" for a split pack)
TGI_MAPS="$TGI_DIR/maps"          # cached snapshot maps, by snapshot ids
TGI_SMALL=65536                   # a member's data under this stays literal

tgi_num() {   # <cfg key> <default> <min> <max>
  _tv="$(cfg "$1")"; case "$_tv" in ''|*[!0-9]*) _tv="$2" ;; esac
  [ "$_tv" -ge "$3" ] || _tv="$3"; [ "$_tv" -le "$4" ] || _tv="$4"; printf '%s' "$_tv"
}
tgi_enabled() { [ "$(cfg .tg_incremental)" != false ]; }
tgi_conf() {
  TGI_CHUNK_KB="$(tgi_num .tg_inc_chunk_kb 256 64 16384)"
  TGI_PACK_MB="$(tgi_num .tg_inc_pack_mb 128 16 1024)"
  TGI_KEEP="$(tgi_num .tg_inc_keep 0 0 1000)"
}
tgi_log() { command -v audit >/dev/null 2>&1 && audit "tginc: $*"; :; }
tgi_hex64() { case "$1" in *[!0-9a-f]*) return 1 ;; esac; [ "${#1}" = 64 ]; }
tgi_ids_ok() { case "$1" in ''|,*|*,|*,,*|*[!0-9,]*) return 1 ;; esac; }
tgi_codec_ok() { case "$1" in none|gzip|lz4|zstd) return 0 ;; zstd:[1-9]|zstd:1[0-9]|zstd:2[0-2]) return 0 ;; esac; return 1; }
tgi_codec_ext() { case "$1" in *.tar.gz) echo gzip ;; *.tar.lz4) echo lz4 ;; *.tar.zst) echo zstd ;; *) echo none ;; esac; }
tgi_name_ok() { case "$1" in ''|.|..|*/*|*[!A-Za-z0-9._-]*) return 1 ;; esac; }

# list-remote -> <w>/remote.json (+ <w>/live: every message id, one per line)
tgi_remote() {
  tg_cmd list-remote > "$1/remote.json"
  "$JQ" -e '.ok==true and (.backups|type)=="array"' "$1/remote.json" >/dev/null 2>&1 || return 1
  # live = message ids of pack messages only, so an id reused by any other message (another
  # channel after a switch, a full backup) never makes a dead index entry look alive
  "$JQ" -r '.backups[] | select((.name // "") | test("^vdbp_.*\\.vdbp\\.tar\\.zst(\\.part[0-9]{3}of[0-9]{3})?$")) | .message_id|tostring' "$1/remote.json" | sort -u > "$1/live"
}
# complete snapshots (parts folded, like helper.sh telegram-list): "<name> <ids>" per line
tgi_snaps() {
  "$JQ" -r 'def part: (.name // "") | capture("^(?<base>.+)\\.part(?<i>[0-9]{3})of(?<n>[0-9]{3})$"); def isp: [part] | length > 0;
    [ (.backups | map(select(isp | not))[]),
      (.backups | map(select(isp)) | group_by(part | .base + "/" + .n)[] | sort_by(part.i) | unique_by(part.i) as $p | ($p[0] | part) as $h
        | select(($p | length) == ($h.n | tonumber)) | $p[0] + {name:$h.base, message_id:($p | map(.message_id | tostring) | join(","))}) ]
    | .[] | select((.name // "") | test("\\.vdbi\\.tar$")) | "\(.name) \(.message_id|tostring)"' "$1/remote.json"
}
# raw pack messages (parts not folded) older than <grace> seconds, judged by the UTC stamp in the
# pack name (a pack another run is still uploading for its not-yet-stored snapshot is never
# taken for garbage): one message id per line
tgi_pack_msgs() {   # <w> <grace seconds>
  "$JQ" -r --argjson g "${2:-21600}" '(now - $g | strftime("%Y%m%dT%H%M%SZ")) as $cut
    | .backups[] | select((.name // "") | test("^vdbp_[0-9]{8}T[0-9]{6}Z_[a-z0-9]+\\.vdbp\\.tar\\.zst(\\.part[0-9]{3}of[0-9]{3})?$"))
    | select((.name | capture("^vdbp_(?<t>[0-9]{8}T[0-9]{6}Z)").t) <= $cut) | .message_id|tostring' "$1/remote.json"
}
tgi_all_live() {   # <ids> <livefile>; every id of a (split) object is in the channel
  for _ai in $(printf '%s' "$1" | tr ',' ' '); do grep -qx "$_ai" "$2" || return 1; done
}

# download object <ids> to <out> (parts concatenated in order)
tgi_get() {
  tgi_ids_ok "$1" || return 1
  case "$1" in
    *,*) _gd="$2.d"; rm -rf "$_gd"; mkdir -p "$_gd"
         printf '%s\n' "$1" | tr ',' '\n' > "$_gd/refs"; _gn="$(grep -c . "$_gd/refs")"
         ( tg_par_run down "$_gd" "$_gn" ) || { rm -rf "$_gd"; return 1; }
         _gi=1; : > "$2"
         while [ "$_gi" -le "$_gn" ]; do cat "$_gd/p$_gi" >> "$2" || { rm -rf "$_gd"; return 1; }; _gi=$((_gi + 1)); done
         rm -rf "$_gd" ;;
    *)   rm -f "$2"; tg_ok "$(tg_cmd download --ref "$1" --out "$2" --opid "$OPID")" || return 1 ;;
  esac
  [ -s "$2" ]
}
# extract a tar stream (stdin is a FILE path arg) into <dir>, refusing anything but flat
# or one-level safe names
tgi_untar() {   # <tarfile> <dir>
  _ul="$("$TAR" -t -f "$1" 2>/dev/null)" || return 1
  [ -n "$_ul" ] || return 1
  # only regular files and directories (no links/devices that could point outside)
  "$TAR" -t -v -f "$1" 2>/dev/null | cut -c1 | grep -q -v '^[-d]$' && return 1
  while IFS= read -r _um; do
    _um="${_um#./}"; [ -z "$_um" ] && continue
    case "$_um" in */*/*/*) return 1 ;; esac
    _uold="$IFS"; IFS=/; set -f
    for _up in $_um; do tgi_name_ok "$_up" || { IFS="$_uold"; set +f; return 1; }; done
    IFS="$_uold"; set +f
  done <<UEOF
$_ul
UEOF
  mkdir -p "$2" && "$TAR" -x -f "$1" -C "$2" 2>/dev/null
}
# snapshot map for <ids> -> <out> (cache, else download the snapshot)
tgi_map() {   # <ids> <out> <snapshot name>
  tgi_ids_ok "$1" && tgi_name_ok "$3" || return 1
  mkdir -p "$TGI_MAPS"; _mk="$TGI_MAPS/$1_$3.tsv"
  if [ -s "$_mk" ]; then cp "$_mk" "$2"; return; fi
  _mw="$STATE/staging/tgim.$OPID"; rm -rf "$_mw"; mkdir -p "$_mw"
  tgi_get "$1" "$_mw/s.zst" && "$ZSTD" -dqc "$_mw/s.zst" > "$_mw/s.tar" && tgi_untar "$_mw/s.tar" "$_mw/x" \
    && [ -f "$_mw/x/map.tsv" ] && [ "$("$JQ" -r '.name // empty' "$_mw/x/meta.json" 2>/dev/null)" = "$3" ] \
    && cp "$_mw/x/map.tsv" "$_mk" && cp "$_mw/x/map.tsv" "$2"
  _mr=$?; rm -rf "$_mw"; return $_mr
}

# drop index entries whose pack is gone (one grep pass, no per-pack loop); rebuild from snapshot
# maps when it ends up empty. With <pkg> (the streaming path) the full rebuild is skipped: only
# the newest snapshot of that app is merged in (tgi_seed_pkg), so a reset or a new phone costs one
# small download before the upload starts instead of one per snapshot in the channel.
tgi_index_sync() {   # <w> [pkg]
  mkdir -p "$TGI_DIR" "$TGI_MAPS"; chmod 700 "$TGI_DIR" 2>/dev/null
  [ -f "$TGI_IDX" ] || : > "$TGI_IDX"
  # a line cut short (power loss mid-append) or garbage is dropped, never trusted as "known"
  grep -E '^[0-9a-f]{64} [0-9]+(,[0-9]+)*;$' "$TGI_IDX" > "$1/idx.ok"; mv -f "$1/idx.ok" "$TGI_IDX"
  : > "$1/dead"
  cut -d' ' -f2 "$TGI_IDX" | tr -d ';' | sort -u > "$1/ipacks"
  tr ',' '\n' < "$1/ipacks" | grep . | sort -u > "$1/iids"
  if [ -s "$1/live" ]; then grep -v -x -F -f "$1/live" "$1/iids" > "$1/deadids"; else cp "$1/iids" "$1/deadids"; fi
  # a pack entry is dead when any of its ids is gone (-w: "12" never matches inside "123")
  if [ -s "$1/deadids" ]; then
    grep -w -F -f "$1/deadids" "$1/ipacks" | sed 's/^/ /; s/$/;/' > "$1/dead"
  fi
  if [ -s "$1/dead" ]; then grep -v -F -f "$1/dead" "$TGI_IDX" > "$1/idx.new"; mv -f "$1/idx.new" "$TGI_IDX"; fi
  if [ ! -s "$TGI_IDX" ] && [ -z "${2:-}" ]; then
    tgi_snaps "$1" | while read -r _sn _si; do
      tgi_map "$_si" "$1/m.tsv" "$_sn" && cat "$1/m.tsv" >> "$1/idx.rb"
    done
    [ -s "$1/idx.rb" ] && tgi_merge "$1" "$1/idx.rb" && tgi_log "index rebuilt from snapshots ($(grep -c . "$TGI_IDX") chunks)"
  fi
  [ -n "${2:-}" ] && tgi_seed_pkg "$1" "$2"
  cut -d' ' -f1 "$TGI_IDX" > "$1/known"
}
# merge map lines <file> into the index, keeping only chunks whose packs are all in the channel
tgi_merge() {   # <w> <file>
  : > "$1/rb.ok"
  sort -u "$2" | grep -E '^[0-9a-f]{64} [0-9]+(,[0-9]+)*;$' > "$1/rb.in"
  if [ -s "$1/rb.in" ]; then
    cut -d' ' -f2 "$1/rb.in" | tr -d ';' | sort -u > "$1/rb.packs"
    tr ',' '\n' < "$1/rb.packs" | grep . | sort -u | grep -v -x -F -f "$1/live" > "$1/rb.dead"
    if [ -s "$1/rb.dead" ]; then
      grep -w -F -f "$1/rb.dead" "$1/rb.packs" | sed 's/^/ /; s/$/;/' > "$1/rb.deadp"
      grep -v -F -f "$1/rb.deadp" "$1/rb.in" > "$1/rb.ok"
    else cp "$1/rb.in" "$1/rb.ok"; fi
  fi
  cat "$TGI_IDX" "$1/rb.ok" | sort -u -k1,1 > "$1/idx.m" && mv -f "$1/idx.m" "$TGI_IDX"
}
# lazy per-app seed: the newest snapshot of <pkg> whose map is not cached yet is fetched once and
# its live chunks join the index, so an app's next backup dedups against its previous one even
# after the index was lost
tgi_seed_pkg() {   # <w> <pkg>
  _sp="$(printf '%s' "$2" | sed 's/[.]/\\./g')"
  _sl="$(tgi_snaps "$1" | grep "^${_sp}__" | sort -r | head -1)"
  [ -n "$_sl" ] || return 0
  _ssn="${_sl%% *}"; _ssi="${_sl#* }"
  [ -s "$TGI_MAPS/${_ssi}_$_ssn.tsv" ] && [ -s "$TGI_IDX" ] && return 0
  tgi_map "$_ssi" "$1/seed.tsv" "$_ssn" || return 0
  tgi_merge "$1" "$1/seed.tsv"; tgi_log "index seeded from $_ssn"
}

# ---- packing ----
# A full pack is compressed here and then uploaded in the background (tgi_up_job), so chunking
# goes on while the network works. At most TGI_INFLIGHT packs wait on disk or upload at a time
# (bounded queue: staging never holds more than that many packs). The first packs of a run are
# small (16, 32, 64 MiB, then .tg_inc_pack_mb) so the first upload starts within seconds.
tgi_pack_limit() {   # current pack size limit in KiB
  _pl=$((16 << ${TGI_FLUSHN:-0})); [ "$_pl" -le "$TGI_PACK_MB" ] || _pl="$TGI_PACK_MB"
  printf '%s' $((_pl * 1024))
}
# upload one pack in the background with a private copy of the session (concurrent processes
# must never rewrite the one session file); no --opid, so parallel jobs never share a progress file.
# One retry after a pause, so a short network drop or a FLOOD_WAIT does not fail the backup.
tgi_up_job() (   # <w> <k>
  _jd="$1/up.$2"; _js="$TG_STATE/par.$OPID.pk$2"
  echo 0 > /proc/self/oom_score_adj 2>/dev/null   # under memory pressure the uploader goes before system apps
  rm -rf "$_js"
  mkdir -p "$_js/creds" "$_js/dests" && chmod 700 "$_js" && cp "$TG_STATE/creds/telegram.session" "$_js/creds/" || { : > "$_jd/fail"; exit 1; }
  cp "$TG_STATE/dests/telegram.json" "$_js/dests/" 2>/dev/null
  TG_STATE="$_js"; TG_LABEL=""
  _jn="$(cat "$_jd/name")"; _jt=0
  while [ "$_jt" -lt 2 ]; do
    _jsz="$(stat -c %s "$_jd/f/$_jn" 2>/dev/null)"
    if [ -n "$_jsz" ] && [ "$_jsz" -le $((TG_PART_MB * 1048576)) ] 2>/dev/null; then
      _jo="$(tg_cmd upload --dir "$_jd/f")"
      tg_ok "$_jo" && TG_IDS="$(printf '%s' "$_jo" | "$JQ" -r '.uploaded[0].message_id // empty' 2>/dev/null)" || TG_IDS=""
    else
      TG_IDS=""; tg_upload "$_jd/f" "$_jn" >/dev/null 2>&1 || TG_IDS=""
    fi
    if tgi_ids_ok "$TG_IDS"; then printf '%s\n' "$TG_IDS" > "$_jd/ids"; rm -rf "$_js"; exit 0; fi
    _jt=$((_jt + 1)); [ "$_jt" -lt 2 ] && sleep 15
  done
  rm -rf "$_js"; : > "$_jd/fail"; exit 1
)
# collect finished uploads: index their chunks; <all> waits for every job. 1 = an upload failed.
tgi_pack_reap() {   # <w> [all]
  _rf=0
  for _rd in "$1"/up.*; do
    [ -d "$_rd" ] || continue
    if [ -f "$_rd/ids" ]; then
      _rids="$(cat "$_rd/ids")"
      sed "s/\$/ $_rids;/" "$_rd/list" >> "$TGI_IDX"
      printf '%s\n' "$_rids" >> "$1/newpacks"
      _rkb="$(cat "$_rd/kb" 2>/dev/null)"; case "$_rkb" in ''|*[!0-9]*) _rkb=0 ;; esac
      TGI_UPKB=$(( ${TGI_UPKB:-0} + _rkb ))
      TGI_UPDONE=$(( ${TGI_UPDONE:-0} + 1 )); rm -rf "$_rd"
    elif [ -f "$_rd/fail" ]; then _rf=1; rm -rf "$_rd"
    elif [ -f "$_rd/pid" ] && ! kill -0 "$(cat "$_rd/pid")" 2>/dev/null && [ ! -f "$_rd/ids" ]; then
      _rf=1; rm -rf "$_rd"   # the job died without a result
    fi
  done
  if [ "${2:-}" = all ]; then
    while [ -n "$(ls -d "$1"/up.* 2>/dev/null)" ]; do
      sleep 1
      tgi_pack_reap "$1" || _rf=1
    done
  fi
  [ "$_rf" = 0 ] || tgi_log "pack upload failed"
  tgi_progress
  return $_rf
}
tgi_inflight() { ls -d "$1"/up.* 2>/dev/null | grep -c .; }
# progress for the producer (tgs_finish): "<packs up> <packs> <KiB up> <KiB sealed> <KiB pending>
# <epoch of first pack> <chunking done 0|1>", all KiB so mksh 32-bit math holds up to 2 TiB
tgi_progress() {
  [ -n "${TGI_PROGF:-}" ] || return 0
  printf '%s %s %s %s %s %s %s\n' "${TGI_UPDONE:-0}" "${TGI_PKN:-0}" "${TGI_UPKB:-0}" "${TGI_SEALKB:-0}" "${TGI_PKB:-0}" \
    "${TGI_T0:-0}" "${TGI_CHDONE:-0}" > "$TGI_PROGF.t" && mv -f "$TGI_PROGF.t" "$TGI_PROGF"; :
}
tgi_pack_flush() {   # <w>; seal the pending pack (if any) and hand it to a background upload
  [ -n "$(ls "$1/pk" 2>/dev/null)" ] || return 0
  tgi_pack_reap "$1" || return 1
  while [ "$(tgi_inflight "$1")" -ge "${TGI_INFLIGHT:-2}" ]; do
    sleep 1; tgi_pack_reap "$1" || return 1
  done
  _pn="vdbp_$(date -u +%Y%m%dT%H%M%SZ)_$(tr -dc 'a-z0-9' </dev/urandom 2>/dev/null | head -c 10)"
  case "$_pn" in *_) _pn="${_pn}p$$x${TGI_PKN:-0}" ;; esac; TGI_PKN=$(( ${TGI_PKN:-0} + 1 )); _pn="$_pn.vdbp.tar.zst"
  _pk="$1/up.$TGI_PKN"; rm -rf "$_pk"; mkdir -p "$_pk/f" || return 1
  ls "$1/pk" > "$_pk/list"
  printf '%s' "$_pn" > "$_pk/name"
  # level 3: the chunks are mostly media/APK bytes that do not shrink much more, so a higher level
  # only burns CPU and battery before the upload
  "$TAR" -C "$1/pk" -c -f - . | "$ZSTD" -q -3 > "$_pk/f/$_pn" || return 1
  _pkb="$(du -k "$_pk/f/$_pn" 2>/dev/null | cut -f1)"; case "$_pkb" in ''|*[!0-9]*) _pkb=0 ;; esac
  printf '%s' "$_pkb" > "$_pk/kb"; TGI_SEALKB=$(( ${TGI_SEALKB:-0} + _pkb ))
  [ "${TGI_T0:-0}" != 0 ] || TGI_T0="$(date +%s)"
  rm -rf "$1/pk"; mkdir -p "$1/pk"; TGI_PKB=0; TGI_FLUSHN=$(( ${TGI_FLUSHN:-0} + 1 ))
  tgi_up_job "$1" "$TGI_PKN" &
  echo "$!" > "$_pk/pid"
  tgi_progress
}
# hash the chunk files <dir>/c.* in order, record them in the recipe, stage the new ones.
# Sizes come from one stat call for the whole member (no per-chunk stat).
tgi_take_chunks() {   # <w> <recipe>
  ls "$1/ck" 2>/dev/null | grep -q . || return 0
  ( cd "$1/ck" && sha256sum c.* ) > "$1/ck.sum" || return 1
  ( cd "$1/ck" && stat -c '%s' c.* ) > "$1/ck.sz" || return 1
  # new = not in the index/known list (one grep for the whole member), marked as files
  rm -rf "$1/nw"; mkdir -p "$1/nw"
  if [ -s "$1/known" ]; then cut -d' ' -f1 "$1/ck.sum" | sort -u | grep -v -x -F -f "$1/known" > "$1/ck.new" 2>/dev/null
  else cut -d' ' -f1 "$1/ck.sum" | sort -u > "$1/ck.new"; fi
  ( cd "$1/nw" && xargs touch < "$1/ck.new" ) 2>/dev/null
  _tl="$(tgi_pack_limit)"
  paste -d' ' "$1/ck.sum" "$1/ck.sz" > "$1/ck.all" || return 1
  while read -r _ch _cf _cs; do
    _cf="${_cf#\*}"; tgi_hex64 "$_ch" || return 1
    printf 'C %s\n' "$_ch" >> "$2"; printf '%s\n' "$_ch" >> "$1/refs"
    if [ -f "$1/nw/$_ch" ]; then
      rm -f "$1/nw/$_ch"
      mv "$1/ck/$_cf" "$1/pk/$_ch" || return 1
      printf '%s\n' "$_ch" >> "$1/known"
      TGI_PKB=$((TGI_PKB + (_cs + 1023) / 1024))
      if [ "$TGI_PKB" -ge "$_tl" ]; then tgi_pack_flush "$1" || return 1; _tl="$(tgi_pack_limit)"; fi
    fi
  done < "$1/ck.all"
  rm -rf "$1/ck" "$1/nw"; mkdir -p "$1/ck"
}

# cut one backup file into its recipe + literal bytes. <sha> (optional) is the sha256 the
# manifest recorded for the stored file: with TGI_VERIFY=true the file is re-hashed and must match
# (this read replaces the separate verify pass), otherwise it is trusted. An uncompressed .tar is
# read in place (no decompressed copy, and tar -tvR seeks over the member data).
tgi_file() {   # <w> <file> <name> <comp> [sha]
  _fw="$1"; _ff="$2"; _fn="$3"; _fc="$4"; _fsha="${5:-}"
  tgi_hex64 "$_fsha" || _fsha=""
  _fr="$_fw/snap/r/$_fn.r"; _fl="$_fw/snap/l/$_fn.l"; : > "$_fl"
  _fk=raw; _fu="$_fw/u.tar"
  case "$_fn" in *.age) : ;; *.tar) _fk=tar; _fu="$_ff" ;; *.tar.zst|*.tar.gz|*.tar.lz4) _fk=tar ;; esac
  if [ -n "$_fsha" ] && [ "${TGI_VERIFY:-false}" = true ]; then
    [ "$(sha256sum "$_ff" | cut -d' ' -f1)" = "$_fsha" ] || { tgi_log "verify mismatch $_fn"; return 1; }
  fi
  if [ "$_fk" = tar ]; then
    { [ "$_fu" = "$_ff" ] || decomp "$_ff" > "$_fu" 2>/dev/null; } && "$TAR" -t -v -R --numeric-owner -f "$_fu" > "$_fw/u.lst" 2>/dev/null \
      && grep -q '^block [0-9][0-9]*: ' "$_fw/u.lst" || { _fk=raw; _fu="$_fw/u.tar"; }
  fi
  if [ "$_fk" = raw ]; then
    _fs="$(stat -c %s "$_ff")"
    if [ -n "$_fsha" ]; then _fh="$_fsha"; else _fh="$(sha256sum "$_ff" | cut -d' ' -f1)"; fi
    printf 'H %s %s raw -\n' "$_fh" "$_fs" > "$_fr"
    if [ "${#_fs}" -le 5 ] && [ "$_fs" -lt "$TGI_SMALL" ]; then cp "$_ff" "$_fl"; printf 'W\n' >> "$_fr"
    else split -b "${TGI_CHUNK_KB}k" -a 6 "$_ff" "$_fw/ck/c." || return 1; tgi_take_chunks "$_fw" "$_fr" || return 1; fi
    rm -f "$_fw/u.tar" "$_fw/u.lst"; return 0
  fi
  _fs="$(stat -c %s "$_fu")"
  # the uncompressed stream of a plain .tar is the stored file itself, so its sha is known
  if [ "$_fu" = "$_ff" ] && [ -n "$_fsha" ]; then _fh="$_fsha"; else _fh="$(sha256sum "$_fu" | cut -d' ' -f1)"; fi
  tgi_codec_ok "$_fc" || _fc="$(tgi_codec_ext "$_fn")"
  printf 'H %s %s tar %s\n' "$_fh" "$_fs" "$_fc" > "$_fr"
  # plan: "L <blk> <nblk>" literal region, "D <blk> <nblk>" chunked data region (512-byte blocks)
  "$JQ" -R -r -n --argjson fsz "$_fs" --argjson small "$TGI_SMALL" '
    [inputs | capture("^block (?<b>[0-9]+): (?<p>\\S+)(\\s+(?<o>\\S+)\\s+(?<s>\\S+))?") ] as $rows
    | ($fsz / 512 | floor) as $tot
    | ([$rows[] | select(.p == "**")] | map(.b|tonumber) | min // $tot) as $eof
    | [$rows[] | select(.p != "**") | {b:(.b|tonumber), s:((.s // "0") | if test("^[0-9]+$") then tonumber else 0 end)}] as $m
    | [ (if ($m|length) > 0 and $m[0].b > 0 then {t:"L", b:0, n:$m[0].b} else empty end),
        (range(0; $m|length) as $i | $m[$i] as $x
          | (if $i + 1 < ($m|length) then $m[$i+1].b else $eof end) as $e
          | ($e - $x.b) as $span
          | ([(($x.s + 511) / 512 | floor), $span] | min) as $d
          | ([$d, $span - 1] | min | if . < 0 then 0 else . end) as $d
          # data sits right after the member header block (ustar/gnu/pax: -R names the real
          # header, so a pax extended header of the NEXT member trails this span as literal)
          | ({t:"L", b:$x.b, n:1}),
            (if $d * 512 >= $small then {t:"D", b:($x.b + 1), n:$d} else {t:"L", b:($x.b + 1), n:$d} end),
            ({t:"L", b:($x.b + 1 + $d), n:($span - 1 - $d)})),
        {t:"L", b:$eof, n:($tot - $eof)} ]
    | map(select(.n > 0))
    | reduce .[] as $s ([]; if (length > 0) and (.[-1].t == "L") and ($s.t == "L") and (.[-1].b + .[-1].n == $s.b)
                             then .[-1].n += $s.n else . + [$s] end)
    | .[] | "\(.t) \(.b) \(.n)"' < "$_fw/u.lst" > "$_fw/u.plan" || return 1
  # tail bytes past the last whole block (never in a valid tar, kept for exactness)
  _ftb="$("$JQ" -n --argjson f "$_fs" '$f % 512')"
  _flb=0   # literal file size in blocks
  while read -r _pt _pb _pc; do
    case "$_pt" in
      L) dd if="$_fu" bs=512 skip="$_pb" count="$_pc" 2>/dev/null >> "$_fl" || return 1
         printf 'B %s %s\n' "$_flb" "$_pc" >> "$_fr"; _flb=$((_flb + _pc)) ;;
      D) dd if="$_fu" bs=512 skip="$_pb" count="$_pc" 2>/dev/null | split -b "${TGI_CHUNK_KB}k" -a 6 - "$_fw/ck/c." || return 1
         tgi_take_chunks "$_fw" "$_fr" || return 1 ;;
    esac
  done < "$_fw/u.plan"
  if [ "$_ftb" != 0 ]; then
    tail -c "$_ftb" "$_fu" > "$_fw/u.tail"; cp "$_fw/u.tail" "$_fl.t"; printf 'T\n' >> "$_fr"; rm -f "$_fw/u.tail"
  fi
  [ "$_fu" = "$_ff" ] || rm -f "$_fu"
  rm -f "$_fw/u.lst" "$_fw/u.plan"
}

# one incremental run at a time per device (the index and GC are shared); a lock left by a
# dead process is taken over
tgi_lock() {
  mkdir -p "$TGI_DIR"; TGI_LOCKMODE=""
  if command -v flock >/dev/null 2>&1; then
    # flock: released by the kernel when the holder dies, so there is no stale-lock case
    exec 9>"$TGI_DIR/lock.f" && flock -w 1800 9 && { TGI_LOCKMODE=flock; return 0; }
    exec 9>&- 2>/dev/null; return 1
  fi
  # fallback: mkdir lock holding a pid file. A stale one (dead pid, or no pid after 2 min) is
  # renamed away atomically by the one waiter whose rename wins, re-checked after the rename so a
  # fresh lock taken in between is put back untouched.
  _lw=0
  while ! mkdir "$TGI_DIR/lock" 2>/dev/null; do
    _lp="$(cat "$TGI_DIR/lock/pid" 2>/dev/null)"; _lst=0
    if [ -n "$_lp" ]; then kill -0 "$_lp" 2>/dev/null || _lst=1
    else
      _lm="$(stat -c %Y "$TGI_DIR/lock" 2>/dev/null)"; _ln="$(date +%s)"
      [ -n "$_lm" ] && [ $((_ln - _lm)) -gt 120 ] && _lst=1
    fi
    if [ "$_lst" = 1 ] && mv "$TGI_DIR/lock" "$TGI_DIR/lock.dead.$$" 2>/dev/null; then
      _lp2="$(cat "$TGI_DIR/lock.dead.$$/pid" 2>/dev/null)"
      if [ -n "$_lp2" ] && [ "$_lp2" != "$_lp" ] && kill -0 "$_lp2" 2>/dev/null; then
        mv "$TGI_DIR/lock.dead.$$" "$TGI_DIR/lock" 2>/dev/null || rm -rf "$TGI_DIR/lock.dead.$$"
      else rm -rf "$TGI_DIR/lock.dead.$$"; fi
      continue
    fi
    [ "$_lw" -ge 360 ] && return 1
    sleep 5; _lw=$((_lw + 1))
  done
  echo $$ > "$TGI_DIR/lock/pid.$$" && mv -f "$TGI_DIR/lock/pid.$$" "$TGI_DIR/lock/pid"
  TGI_LOCKMODE=dir
}
tgi_unlock() { case "$TGI_LOCKMODE" in flock) exec 9>&- ;; dir) rm -rf "$TGI_DIR/lock" ;; esac; TGI_LOCKMODE=""; }

# ---- backup ----
# <dest dir> <snapshot name>; 0 = snapshot stored (whole finished backup dir, the classic path)
tgi_backup() {
  tgi_lock || { tgi_log "lock busy"; return 1; }
  tgi_backup_locked "$@"; _blr=$?
  tgi_unlock; return $_blr
}
tgi_work() {   # <w>; fresh work dir
  rm -rf "$1"; mkdir -p "$1/snap/r" "$1/snap/l" "$1/pk" "$1/ck" "$1/out" && chmod 700 "$1" || return 1
  TGI_PKB=0; TGI_PKN=0; TGI_FLUSHN=0; TGI_UPDONE=0; TGI_UPKB=0; TGI_SEALKB=0; TGI_T0=0; TGI_CHDONE=0; : > "$1/refs"; : > "$1/newpacks"; : > "$1/done.lst"
}
# a dir entry that is safe to chunk, by name (regular file, flat, plain name)
tgi_entry_ok() { [ -f "$1" ] && [ ! -L "$1" ] && tgi_name_ok "${1##*/}"; }
tgi_backup_locked() {
  tgi_conf
  tgi_name_ok "$2" || return 2
  _bd="$1"; _bn="$2"
  _bw="$STATE/staging/tgi.$OPID"; tgi_work "$_bw" || return 1
  tgi_remote "$_bw" || { tgi_log "list-remote failed"; rm -rf "$_bw"; return 1; }
  tgi_index_sync "$_bw"
  for _bf in "$_bd"/* "$_bd"/.[!.]*; do
    [ -e "$_bf" ] || [ -L "$_bf" ] || continue
    tgi_entry_ok "$_bf" || { tgi_log "not incremental-safe: ${_bf##*/}"; rm -rf "$_bw"; return 2; }
  done
  tgi_rest "$_bw" "$_bd" || { tgi_pack_reap "$_bw" all; rm -rf "$_bw"; return 1; }
  tgi_seal "$_bw" "$_bn"; _blr=$?
  rm -rf "$_bw"; return $_blr
}
# chunk every file of <dir> not in <w>/done.lst (manifest lookups for the codec)
tgi_rest() {   # <w> <dir>
  for _bf in "$2"/* "$2"/.[!.]*; do
    [ -e "$_bf" ] || [ -L "$_bf" ] || continue
    _bb="${_bf##*/}"
    grep -q -x -F "$_bb" "$1/done.lst" && continue
    tgi_entry_ok "$_bf" || { tgi_log "not incremental-safe: $_bb"; return 1; }
    _bc="$("$JQ" -r --arg a "$_bb" '[.items[]? | select(.archive==$a) | .compression][0] // empty' "$2/manifest.json" 2>/dev/null)"
    tgi_file "$1" "$_bf" "$_bb" "$_bc" || { tgi_log "chunking failed $_bb"; return 1; }
    printf '%s\n' "$_bb" >> "$1/done.lst"
  done
}
# flush the last pack, wait for every upload, then build, upload and index the snapshot + GC
tgi_seal() {   # <w> <snapshot name>
  _bw="$1"; _bn="$2"
  tgi_pack_flush "$_bw" || { tgi_pack_reap "$_bw" all; return 1; }
  tgi_pack_reap "$_bw" all || return 1
  sort -u "$_bw/refs" > "$_bw/refs.u"
  if [ -s "$_bw/refs.u" ]; then
    sed 's/$/ /' "$_bw/refs.u" > "$_bw/refs.p"
    grep -F -f "$_bw/refs.p" "$TGI_IDX" | sort -u -k1,1 > "$_bw/snap/map.tsv"
  else : > "$_bw/snap/map.tsv"; fi
  [ "$(grep -c . "$_bw/snap/map.tsv")" = "$(grep -c . "$_bw/refs.u")" ] || { tgi_log "map incomplete"; return 1; }
  "$JQ" -n --arg f "$TGI_FMT" --arg n "$_bn" --argjson ck "$TGI_CHUNK_KB" --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    --argjson nc "$(grep -c . "$_bw/refs.u")" '{format:$f, name:$n, chunk_kb:$ck, chunks:$nc, created_at:$at}' > "$_bw/snap/meta.json"
  "$TAR" -C "$_bw/snap" -c -f - . | "$ZSTD" -q -9 > "$_bw/out/$_bn" || return 1
  TG_IDS="$( tg_upload "$_bw/out" "$_bn" >/dev/null 2>&1 && printf '%s' "$TG_IDS" )"
  [ -n "$TG_IDS" ] || { tgi_log "snapshot upload failed $_bn"; return 1; }
  tgi_ids_ok "$TG_IDS" && { mkdir -p "$TGI_MAPS"; cp "$_bw/snap/map.tsv" "$TGI_MAPS/${TG_IDS}_$_bn.tsv"; }
  tgi_log "snapshot $_bn stored: $(grep -c . "$_bw/refs.u") chunks, $(grep -c . "$_bw/newpacks") new pack(s)"
  tgi_gc "$_bw" || tgi_log "gc skipped"
  return 0
}

# ---- streaming (fast start) ----
# The classic path waited for the whole app backup (every archive, compressed, read back, hashed,
# verified) before it even listed the channel. Here a background consumer starts at once: it lists
# the channel and syncs the index while the first archive is still being written, then chunks each
# archive the moment the producer (backup()) finishes it, and its packs upload while the next
# archive is built. Producer -> consumer is a bounded queue (by pending size), consumer -> network
# is bounded by TGI_INFLIGHT packs, so disk use stays at a few archives + a few packs.
# Producer API: tgs_start <dir> <name> <pkg>, tgs_put <file> <comp> <sha>, tgs_finish, tgs_abort.
tgs_start() {
  tgi_conf; tgi_name_ok "$2" || return 1
  TGS_W="$STATE/staging/tgi.$OPID"; tgi_work "$TGS_W" || return 1
  : > "$TGS_W/q"; echo 0 > "$TGS_W/qdone"; TGS_PARENT=$$
  ( tgs_consumer "$1" "$2" "$3" ) &
  TGS_PID=$!
}
tgs_alive() { [ -n "${TGS_PID:-}" ] && kill -0 "$TGS_PID" 2>/dev/null && [ ! -f "$TGS_W/rc" ]; }
# queue line: "<name> <comp|-> <sha|-> <KiB>". The producer waits only while more than one archive
# is pending AND the pending archives exceed TGS_QKB KiB (.tg_queue_mb, default 1024), so small
# items (APKs, profiles) never stall it and a slow network can not fill the staging disk.
tgs_put() {   # <file> <comp> <sha>; returns 1 when the consumer has failed
  tgs_alive || return 1
  _qk="$(du -k "$1" 2>/dev/null | cut -f1)"; case "$_qk" in ''|*[!0-9]*) _qk=0 ;; esac
  printf '%s %s %s %s\n' "${1##*/}" "${2:--}" "${3:--}" "$_qk" >> "$TGS_W/q"
  while :; do
    tgs_alive || return 1
    _qd="$(cat "$TGS_W/qdone" 2>/dev/null)"; case "$_qd" in ''|*[!0-9]*) _qd=0 ;; esac
    _qp=0; _qkb=0
    while read -r _q1 _q2 _q3 _q4; do
      _qp=$((_qp + 1)); [ "$_qp" -le "$_qd" ] && continue
      case "$_q4" in ''|*[!0-9]*) _q4=0 ;; esac; _qkb=$((_qkb + _q4))
    done < "$TGS_W/q"
    { [ $((_qp - _qd)) -le 1 ] || [ "$_qkb" -le "${TGS_QKB:-1048576}" ]; } && return 0
    sleep 1
  done
}
# 32-bit safe human formats: <KiB> -> "123 MiB", <seconds> -> "45s" / "3m12s" / "1h05m"
tgs_mib() { printf '%s MiB' $(( ($1 + 512) / 1024 )); }
tgs_dur() {
  if [ "$1" -lt 60 ]; then printf '%ss' "$1"
  elif [ "$1" -lt 3600 ]; then printf '%sm%02ds' $(($1 / 60)) $(($1 % 60))
  else printf '%sh%02dm' $(($1 / 3600)) $(($1 % 3600 / 60)); fi
}
# Upload phase: the bar moves by bytes (packs uploaded / data to upload), with the measured rate
# and time remaining. The data to upload is exact once chunking is done; before that it also
# counts the archives still queued (an upper bound, dedup only makes it smaller). The producer's
# own phases are scaled into 0-54% while streaming (progx), so this phase owns 55-99%.
tgs_finish() {   # 0 = snapshot stored
  [ -n "${TGS_PID:-}" ] || return 1
  : > "$TGS_W/end"; TGS_DRAIN=1
  while kill -0 "$TGS_PID" 2>/dev/null; do
    _tp="$(cat "$TGS_W/prog" 2>/dev/null)"; set -- $_tp
    _fup="${3:-0}"; _fseal="${4:-0}"; _fpend="${5:-0}"; _ft0="${6:-0}"; _fdone="${7:-0}"
    _fq=0
    if [ "$_fdone" != 1 ]; then
      _qd="$(cat "$TGS_W/qdone" 2>/dev/null)"; case "$_qd" in ''|*[!0-9]*) _qd=0 ;; esac; _qp=0
      while read -r _q1 _q2 _q3 _q4; do
        _qp=$((_qp + 1)); [ "$_qp" -le "$_qd" ] && continue
        case "$_q4" in ''|*[!0-9]*) _q4=0 ;; esac; _fq=$((_fq + _q4))
      done < "$TGS_W/q"
    fi
    _ftot=$((_fseal + _fpend + _fq)); [ "$_ftot" -ge "$_fup" ] || _ftot="$_fup"
    _fpm=1000; [ "$_ftot" -gt 0 ] && _fpm=$((_fup / ((_ftot + 999) / 1000)))
    [ "$_fpm" -le 1000 ] || _fpm=1000
    _fpct=$((55 + 44 * _fpm / 1000))
    _frate=""; _feta=""; _fnow="$(date +%s)"
    if [ "$_ft0" != 0 ] && [ "$_fup" -gt 0 ] && [ "$_fnow" -gt "$_ft0" ]; then
      _fkps=$((_fup / (_fnow - _ft0))); [ "$_fkps" -gt 0 ] || _fkps=1
      _frate="$(tgs_rate "$_fkps")"
      _feta="$(tgs_dur $(( (_ftot - _fup) / _fkps )))"
    fi
    command -v progx >/dev/null 2>&1 && progx "$_fpct" transfer "${PKG:-}" "$_frate" "$_feta" 0 0 "$(tgs_mib "$_fup") / $(tgs_mib "$_ftot")"
    sleep 2
  done
  wait "$TGS_PID" 2>/dev/null
  _tr="$(cat "$TGS_W/rc" 2>/dev/null)"; TGS_PID=""; TGS_DRAIN=0
  rm -rf "$TGS_W"
  [ "$_tr" = 0 ]
}
tgs_rate() {   # <KiB/s> -> "850 KiB/s" | "4.2 MiB/s" (no awk on toybox)
  if [ "$1" -lt 1024 ]; then printf '%s KiB/s' "$1"
  else printf '%s.%s MiB/s' $(($1 / 1024)) $(($1 % 1024 * 10 / 1024)); fi
}
tgs_abort() {
  [ -n "${TGS_PID:-}" ] || return 0
  if command -v _killtree >/dev/null 2>&1; then _killtree "$TGS_PID"; else kill "$TGS_PID" 2>/dev/null; fi
  wait "$TGS_PID" 2>/dev/null; TGS_PID=""; rm -rf "$TGS_W" "$TG_STATE/par.$OPID".pk* 2>/dev/null
}
tgs_consumer() {   # <dir> <name> <pkg>; background
  _kd="$1"; _kn="$2"; _kp="$3"; _kw="$TGS_W"; TGI_PROGF="$_kw/prog"
  echo 0 > /proc/self/oom_score_adj 2>/dev/null
  tgi_lock || { tgi_log "lock busy"; echo 1 > "$_kw/rc"; exit 1; }
  if [ -z "$DPATH" ]; then tg_cmd init-storage >/dev/null 2>&1
  else case "$DPATH" in *[!0-9-]*) tg_cmd init-storage --title "$DPATH" >/dev/null 2>&1 ;;
                         *) tg_cmd init-storage --channel-id "$DPATH" >/dev/null 2>&1 ;; esac; fi
  if ! tgi_remote "$_kw"; then tgi_log "list-remote failed"; tgi_unlock; echo 1 > "$_kw/rc"; exit 1; fi
  tgi_index_sync "$_kw" "$_kp"
  _ki=0; _krc=0
  while :; do
    [ -n "${TGS_PARENT:-}" ] && ! kill -0 "$TGS_PARENT" 2>/dev/null && { _krc=1; break; }
    _kl="$(sed -n "$((_ki + 1))p" "$_kw/q")"
    if [ -z "$_kl" ]; then
      if [ -f "$_kw/end" ] && [ "$(grep -c . "$_kw/q")" -le "$_ki" ]; then break; fi
      sleep 1; continue
    fi
    set -f; set -- $_kl; set +f
    _kf="$1"; _kc="$2"; _ks="$3"; [ "$_kc" = - ] && _kc=""; [ "$_ks" = - ] && _ks=""
    if ! tgi_entry_ok "$_kd/$_kf" || ! tgi_file "$_kw" "$_kd/$_kf" "$_kf" "$_kc" "$_ks"; then
      tgi_log "chunking failed $_kf"; _krc=1; break
    fi
    printf '%s\n' "$_kf" >> "$_kw/done.lst"
    # remote-only: the archive is fully captured (literal bytes + chunk packs), free its space now
    [ "${TGS_RM:-0}" = 1 ] && rm -f "$_kd/$_kf"
    _ki=$((_ki + 1)); echo "$_ki" > "$_kw/qdone"; tgi_progress
  done
  if [ "$_krc" = 0 ]; then tgi_rest "$_kw" "$_kd" || _krc=1; fi
  TGI_CHDONE=1; tgi_progress
  if [ "$_krc" = 0 ]; then tgi_seal "$_kw" "$_kn" || _krc=1
  else tgi_pack_reap "$_kw" all; fi
  tgi_unlock
  echo "$_krc" > "$_kw/rc"; exit "$_krc"
}

# ---- GC / retention ----
tgi_del() {   # <file of ids>; deletes in batches of 50
  [ -s "$1" ] || return 0
  _dl=""; _dn=0
  while IFS= read -r _di; do
    tgi_ids_ok "$_di" || continue
    _dl="$_dl${_dl:+,}$_di"; _dn=$((_dn + 1))
    if [ "$_dn" -ge 50 ]; then tg_ok "$(tg_cmd delete --ref "$_dl")" || return 1; _dl=""; _dn=0; fi
  done < "$1"
  [ -z "$_dl" ] || tg_ok "$(tg_cmd delete --ref "$_dl")"
}
tgi_gc() {   # <w>
  _gw="$1"
  tgi_remote "$_gw" || return 1
  tgi_snaps "$_gw" | sort > "$_gw/snaps"
  if [ "${TGI_KEEP:-0}" -gt 0 ]; then
    : > "$_gw/sdel"
    cut -d' ' -f1 "$_gw/snaps" | sed 's/__.*//' | sort -u | while IFS= read -r _gp; do
      grep "^$(printf '%s' "$_gp" | sed 's/[.]/\\./g')__" "$_gw/snaps" | sort -r | sed -n "$((TGI_KEEP + 1)),\$p" >> "$_gw/sdel"
    done
    if [ -s "$_gw/sdel" ]; then
      cut -d' ' -f2 "$_gw/sdel" | tr ',' '\n' > "$_gw/sdel.ids"
      tgi_del "$_gw/sdel.ids" || return 1
      while read -r _gxn _gx; do rm -f "$TGI_MAPS/${_gx}_$_gxn.tsv"; done < "$_gw/sdel"
      grep -v -x -F -f "$_gw/sdel" "$_gw/snaps" > "$_gw/snaps.k"; mv -f "$_gw/snaps.k" "$_gw/snaps"
      tgi_log "retention removed $(grep -c . "$_gw/sdel") snapshot(s)"
    fi
  fi
  : > "$_gw/ref"; : > "$_gw/gcfail"
  while read -r _gs _gi; do
    if tgi_map "$_gi" "$_gw/gm.tsv" "$_gs"; then cut -d' ' -f2 "$_gw/gm.tsv" | tr -d ';' | tr ',' '\n' >> "$_gw/ref"
    else : > "$_gw/gcfail"; fi
  done < "$_gw/snaps"
  [ -s "$_gw/gcfail" ] && { tgi_log "gc: a snapshot map is unreadable, keeping all packs"; return 1; }
  cat "$_gw/newpacks" 2>/dev/null | tr ',' '\n' >> "$_gw/ref"
  sort -u "$_gw/ref" > "$_gw/ref.u"
  tgi_pack_msgs "$_gw" "$(tgi_num .tg_inc_gc_grace_s 21600 0 604800)" | sort -u > "$_gw/packs"
  if [ -s "$_gw/ref.u" ]; then grep -v -x -F -f "$_gw/ref.u" "$_gw/packs" > "$_gw/pdel"; else cp "$_gw/packs" "$_gw/pdel"; fi
  if [ -s "$_gw/pdel" ]; then
    tgi_del "$_gw/pdel" || return 1
    tgi_log "gc removed $(grep -c . "$_gw/pdel") pack message(s)"
    tgi_remote "$_gw" && tgi_index_sync "$_gw"
  fi
  # forget cached maps of snapshots that are gone
  for _gm in "$TGI_MAPS"/*.tsv; do
    [ -f "$_gm" ] || continue; _gk="${_gm##*/}"; _gk="${_gk%.tsv}"
    grep -q -x -F "${_gk#*_} ${_gk%%_*}" "$_gw/snaps" || rm -f "$_gm"
  done
  return 0
}

# ---- restore ----
# <downloaded snapshot file> <target dir>; rebuilds the backup dir the normal restore reads
tgi_restore() {
  _rs="$1"; _rd="$2"
  _rw="$STATE/staging/tgir.$OPID"; rm -rf "$_rw"; mkdir -p "$_rw/c"; chmod 700 "$_rw"
  "$ZSTD" -dqc "$_rs" > "$_rw/s.tar" && tgi_untar "$_rw/s.tar" "$_rw/s" || { rm -rf "$_rw"; return 1; }
  [ -f "$_rw/s/map.tsv" ] && [ "$("$JQ" -r '.format // empty' "$_rw/s/meta.json" 2>/dev/null)" = "$TGI_FMT" ] || { rm -rf "$_rw"; return 1; }
  cat "$_rw/s/r/"*.r "$_rw/s/r/".[!.]*.r 2>/dev/null | sed -n 's/^C //p' | sort -u > "$_rw/need"
  if [ -s "$_rw/need" ]; then
    sed 's/$/ /' "$_rw/need" > "$_rw/need.p"
    grep -F -f "$_rw/need.p" "$_rw/s/map.tsv" > "$_rw/nmap"
    [ "$(cut -d' ' -f1 "$_rw/nmap" | sort -u | grep -c .)" = "$(grep -c . "$_rw/need")" ] || { rm -rf "$_rw"; return 1; }
    cut -d' ' -f2 "$_rw/nmap" | tr -d ';' | sort -u > "$_rw/npacks"
    _rn=0; _rt="$(grep -c . "$_rw/npacks")"
    while IFS= read -r _rp; do
      _rn=$((_rn + 1)); command -v prog >/dev/null 2>&1 && prog $((15 + 55 * _rn / (_rt + 1))) fetching "${PKG:-}"
      tgi_get "$_rp" "$_rw/pk" && "$ZSTD" -dqc "$_rw/pk" > "$_rw/pk.tar" && tgi_untar "$_rw/pk.tar" "$_rw/c" \
        || { rm -rf "$_rw"; return 1; }
      rm -f "$_rw/pk" "$_rw/pk.tar"
    done < "$_rw/npacks"
  fi
  mkdir -p "$_rd"; : > "$_rw/fix"
  for _rr in "$_rw/s/r/"*.r "$_rw/s/r/".[!.]*.r; do
    [ -f "$_rr" ] || continue
    _rf="${_rr##*/}"; _rf="${_rf%.r}"; tgi_name_ok "$_rf" || { rm -rf "$_rw"; return 1; }
    _rl="$_rw/s/l/$_rf.l"
    read -r _rh _rsha _rsz _rk _rc < "$_rr"
    [ "$_rh" = H ] && tgi_hex64 "$_rsha" || { rm -rf "$_rw"; return 1; }
    case "$_rk" in raw) : ;; tar) tgi_codec_ok "$_rc" || { tgi_log "restore: bad codec"; rm -rf "$_rw"; return 1; } ;; *) rm -rf "$_rw"; return 1 ;; esac
    sed 1d "$_rr" | while read -r _ro _ra _rb; do
      case "$_ro" in
        C) tgi_hex64 "$_ra" && cat "$_rw/c/$_ra" || exit 1 ;;
        B) dd if="$_rl" bs=512 skip="$_ra" count="$_rb" 2>/dev/null || exit 1 ;;
        W) cat "$_rl" || exit 1 ;;
        T) cat "$_rl.t" || exit 1 ;;
        *) exit 1 ;;
      esac
    done > "$_rw/u" || { rm -rf "$_rw"; return 1; }
    [ "$(sha256sum "$_rw/u" | cut -d' ' -f1)" = "$_rsha" ] || { tgi_log "restore sha mismatch $_rf"; rm -rf "$_rw"; return 1; }
    if [ "$_rk" = tar ]; then
      comp "$_rc" < "$_rw/u" > "$_rd/$_rf" || { rm -rf "$_rw"; return 1; }
      printf '%s %s %s\n' "$_rf" "$(sha256sum "$_rd/$_rf" | cut -d' ' -f1)" "$(stat -c %s "$_rd/$_rf")" >> "$_rw/fix"
    else mv -f "$_rw/u" "$_rd/$_rf"; fi
    rm -f "$_rw/u"
  done
  # a re-compressed archive whose bytes differ from the original: point the manifest at it
  if [ -s "$_rw/fix" ] && [ -f "$_rd/manifest.json" ]; then
    _rchg=0
    while read -r _xa _xs _xn; do
      _xw="$("$JQ" -r --arg a "$_xa" '[.items[]? | select(.archive==$a) | .sha256][0] // empty' "$_rd/manifest.json")"
      [ -z "$_xw" ] || [ "$_xw" = "$_xs" ] && continue
      [ -f "$_rd/manifest.full.age" ] && { tgi_log "restore: encrypted manifest, codec drift on $_xa"; rm -rf "$_rw"; return 1; }
      "$JQ" --arg a "$_xa" --arg s "$_xs" --argjson n "$_xn" '(.items[]? | select(.archive==$a)) |= (.sha256=$s | .stored_bytes=$n)' \
        "$_rd/manifest.json" > "$_rw/m.json" && mv -f "$_rw/m.json" "$_rd/manifest.json" || { rm -rf "$_rw"; return 1; }
      _rchg=1
    done < "$_rw/fix"
    [ "$_rchg" = 1 ] && sha256sum "$_rd/manifest.json" | cut -d' ' -f1 > "$_rd/manifest.json.sha256"
  fi
  rm -rf "$_rw"; return 0
}
